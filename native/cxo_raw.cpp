#include "cxo_trace.h"
#include "cxo_raw.h"
#include <libraw/libraw.h>
#ifdef LIBRAW_FORCE_OPENMP
#if !defined(_OPENMP) || !defined(LIBRAW_USE_OPENMP)
#error Expected OpenMP support in both clang and LibRaw
#endif
#include <omp.h>
#endif
#include <sys/mman.h>
#include <sys/stat.h>
#include <fcntl.h>
#include <unistd.h>
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <stdexcept>
#include <string>
#include <vector>
#include <memory>
#include <cerrno>
#if defined(__aarch64__)
#include <arm_neon.h>
#endif
#if defined(__APPLE__)
#include <dispatch/dispatch.h>
#endif
#if defined(DEBUG) && DEBUG
#include <mach/mach.h>
#endif

namespace {
void check(int result, const char *stage) {
    if (result) throw std::runtime_error(std::string(stage) + ": " + LibRaw::strerror(result));
}

struct Footprint {
    cxo_raw_cancel_fn cancelled = nullptr;
    void *context = nullptr;
    bool stopping() const { return cancelled && cancelled(context); }
    void checkCancellation() const {
        if (stopping()) throw std::runtime_error("RAW decode cancelled");
    }
#if defined(DEBUG) && DEBUG
    uint64_t sampled = 0;
    void record(const char *stage) {
        task_vm_info_data_t vm{};
        mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
        if (task_info(mach_task_self(), TASK_VM_INFO, reinterpret_cast<task_info_t>(&vm), &count) == KERN_SUCCESS) {
            sampled = std::max(sampled, uint64_t(vm.phys_footprint));
            std::fprintf(stderr, "[CxoRaw memory] %s phys_footprint=%llu sampled_peak=%llu process_lifetime_peak=%lld resident=%llu resident_peak=%llu bytes\n",
                         stage, (unsigned long long)vm.phys_footprint, (unsigned long long)sampled,
                         (long long)vm.ledger_phys_footprint_peak, (unsigned long long)vm.resident_size,
                         (unsigned long long)vm.resident_size_peak);
        }
    }
#else
    void record(const char *) {}
#endif
    static int progress(void *context, LibRaw_progress, int, int) {
        auto &state = *static_cast<Footprint *>(context);
        state.record("LibRaw progress");
        return state.stopping() ? 1 : 0;
    }
    Footprint() { record("decode begin"); }
    ~Footprint() { record("decode end (LibRaw destroyed)"); }
};

#if defined(__aarch64__)
// Interleave adjacent rows, then pairs, then groups of four. Each output
// vector contains one column of the original 8x8 tile.
inline void transpose8(uint16x8_t (&v)[8]) {
    for (int i = 0; i < 8; i += 2) {
        auto pair = vtrnq_u16(v[i], v[i+1]);
        v[i] = pair.val[0];
        v[i+1] = pair.val[1];
    }
    for (int base : {0, 4}) for (int i = base; i < base + 2; ++i) {
        auto pair = vtrnq_u32(vreinterpretq_u32_u16(v[i]), vreinterpretq_u32_u16(v[i+2]));
        v[i] = vreinterpretq_u16_u32(pair.val[0]);
        v[i+2] = vreinterpretq_u16_u32(pair.val[1]);
    }
    for (int i = 0; i < 4; ++i) {
        auto a = vreinterpretq_u64_u16(v[i]), b = vreinterpretq_u64_u16(v[i+4]);
        v[i] = vreinterpretq_u16_u64(vtrn1q_u64(a, b));
        v[i+4] = vreinterpretq_u16_u64(vtrn2q_u64(a, b));
    }
}
#endif

// The fixed camera route's copy_mem_image RGB16 conversion, streamed in <= 1 MiB bands.
// LibRaw 0.22.3 has no public band-copy API. Keep its curve lookup and flip mapping exactly.
class CameraRaw : public LibRaw {
public:
    void writeCameraCache(int fd, int w, int h, Footprint &footprint) {
        if ((imgdata.progress_flags & LIBRAW_PROGRESS_THUMB_MASK) < LIBRAW_PROGRESS_PRE_INTERPOLATE)
            throw std::runtime_error("RAW image not developed");
        const auto &p = imgdata.params;
        if (p.output_bps != 16 || imgdata.idata.colors != 3 || !p.no_auto_bright ||
            p.bright != 1 || p.gamm[0] != 1 || p.gamm[1] != 1)
            throw std::runtime_error("Unsupported camera cache conversion parameters");
        // Identical to copy_mem_image: no_auto_bright leaves t_white=0x2000.
        if (libraw_internal_data.output_data.histogram) gamma_curve(p.gamm[0], p.gamm[1], 2, 65536);
        const int rows = std::max(1, int(1024 * 1024 / (size_t(w) * 6)));
        std::vector<uint16_t> band(size_t(w) * std::min(rows, h) * 3);
        const auto &sizes = imgdata.sizes;
        // Only bypass the scalar LUT after verifying every camera code.
        bool identityCurve = true;
        for (int i = 0; i < 65536; ++i) {
            if (imgdata.color.curve[i] != i) { identityCurve = false; break; }
        }
        // Precompute affine source strides for display orientation so inner loops stay branch-free.
        const ptrdiff_t sw = ptrdiff_t(sizes.width), sh = ptrdiff_t(sizes.height);
        const ptrdiff_t yStart = (sizes.flip & 2) ? (sh - 1) : 0;
        const ptrdiff_t xStart = (sizes.flip & 1) ? (sw - 1) : 0;
        const ptrdiff_t origin = yStart * sw + xStart;
        const ptrdiff_t rowStep = (sizes.flip & 4) ? ((sizes.flip & 1) ? -1 : 1) : ((sizes.flip & 2) ? -sw : sw);
        const ptrdiff_t colStep = (sizes.flip & 4) ? ((sizes.flip & 2) ? -sw : sw) : ((sizes.flip & 1) ? -1 : 1);
        const auto *curve = imgdata.color.curve;

        for (int top = 0; top < h; top += rows) {
            footprint.checkCancellation();
            auto convert = [&] {
                const int count = std::min(rows, h - top);
#if defined(__aarch64__)
                if (identityCurve && colStep == 1) {
                    for (int y = 0; y < count; ++y) {
                        const auto *src = reinterpret_cast<const uint16_t *>(imgdata.image + origin + ptrdiff_t(top + y) * rowStep);
                        auto *dst = band.data() + size_t(y) * w * 3;
                        int x = 0;
                        for (; x + 8 <= w; x += 8) {
                            const auto v = vld4q_u16(src + size_t(x) * 4);
                            const uint16x8x3_t rgb = {v.val[0], v.val[1], v.val[2]};
                            vst3q_u16(dst + size_t(x) * 3, rgb);
                        }
                        for (; x < w; ++x) std::copy_n(src + size_t(x) * 4, 3, dst + size_t(x) * 3);
                    }
                } else
#endif
                if (sizes.flip & 4) {
                    // Portrait rows are contiguous in source memory along the output y axis.
                    constexpr int kTile = 16;
                    if (identityCurve) {
                        for (int y0 = 0; y0 < count; y0 += 8) {
                            const int yEnd = std::min(count, y0 + 8);
                            int x = 0;
#if defined(__aarch64__)
                            if (yEnd - y0 == 8) {
                                // Load ascending addresses even for reversed output rows.
                                const int first = top + y0 + (rowStep < 0 ? 7 : 0);
                                for (; x + 8 <= w; x += 8) {
                                    uint16x8_t rgb[3][8];
                                    for (int i = 0; i < 8; ++i) {
                                        const auto idx = origin + ptrdiff_t(first) * rowStep + ptrdiff_t(x + i) * colStep;
                                        auto block = vld4q_u16(imgdata.image[idx]);
                                        for (int c = 0; c < 3; ++c) rgb[c][i] = block.val[c];
                                    }
                                    for (auto &channel : rgb) transpose8(channel);
                                    for (int i = 0; i < 8; ++i) {
                                        const int y = y0 + (rowStep < 0 ? 7-i : i);
                                        uint16x8x3_t pixel = {{rgb[0][i], rgb[1][i], rgb[2][i]}};
                                        vst3q_u16(band.data() + (size_t(y)*w+x)*3, pixel);
                                    }
                                }
                            }
#endif
                            for (; x < w; ++x) {
                                auto idx = origin + ptrdiff_t(top + y0) * rowStep + ptrdiff_t(x) * colStep;
                                for (int y = y0; y < yEnd; ++y, idx += rowStep)
                                    std::copy_n(imgdata.image[idx], 3, band.data() + (size_t(y)*w+x)*3);
                            }
                        }
                    } else {
                        for (int y0 = 0; y0 < count; y0 += kTile) {
                            const int yEnd = std::min(count, y0 + kTile);
                            for (int x0 = 0; x0 < w; x0 += kTile) {
                                const int xEnd = std::min(w, x0 + kTile);
                                for (int x = x0; x < xEnd; ++x) {
                                    ptrdiff_t idx = origin + ptrdiff_t(top + y0) * rowStep + ptrdiff_t(x) * colStep;
                                    auto *dst = band.data() + (size_t(y0) * w + x) * 3;
                                    for (int y = y0; y < yEnd; ++y, idx += rowStep, dst += size_t(w) * 3) {
                                        const auto &pixel = imgdata.image[idx];
                                        dst[0] = curve[pixel[0]]; dst[1] = curve[pixel[1]]; dst[2] = curve[pixel[2]];
                                    }
                                }
                            }
                        }
                    }
                } else if (identityCurve) {
                    for (int y = 0; y < count; ++y) {
                        ptrdiff_t idx = origin + ptrdiff_t(top + y) * rowStep;
                        auto *dst = band.data() + size_t(y) * w * 3;
                        for (int x = 0; x < w; ++x, idx += colStep, dst += 3) {
                            const auto &pixel = imgdata.image[idx];
                            dst[0] = pixel[0]; dst[1] = pixel[1]; dst[2] = pixel[2];
                        }
                    }
                } else {
                    for (int y = 0; y < count; ++y) {
                        ptrdiff_t idx = origin + ptrdiff_t(top + y) * rowStep;
                        auto *dst = band.data() + size_t(y) * w * 3;
                        for (int x = 0; x < w; ++x, idx += colStep, dst += 3) {
                            const auto &pixel = imgdata.image[idx];
                            dst[0] = curve[pixel[0]]; dst[1] = curve[pixel[1]]; dst[2] = curve[pixel[2]];
                        }
                    }
                }
            };
            CXO_TIMED("convert", convert());
            const int count = std::min(rows, h - top);
            const auto *bytes = reinterpret_cast<const char *>(band.data());
            size_t remaining = size_t(w) * count * 6;
            while (remaining) {
                const ssize_t n = CXO_TIMED("write", ::write(fd, bytes, remaining));
                if (n < 0 && errno == EINTR) continue;
                if (n <= 0) throw std::runtime_error("RAW cache write failed");
                bytes += n; remaining -= size_t(n);
            }
            footprint.record("cache band written");
        }
    }
};
struct CacheFile {
    int fd;
    explicit CacheFile(const char *path) : fd(::open(path, O_WRONLY | O_CREAT | O_EXCL, 0600)) {
        if (fd < 0) throw std::runtime_error("Cannot create RAW cache");
    }
    ~CacheFile() { if (fd >= 0) close(fd); }
    void finish() { int f = fd; fd = -1; if (close(f)) throw std::runtime_error("RAW cache close failed"); }
};

struct Mapping {
    int fd = -1;
    void *data = MAP_FAILED;
    size_t bytes;
    Mapping(const char *path, size_t size, bool write) : bytes(size) {
        fd = ::open(path, write ? O_RDWR | O_CREAT | O_EXCL : O_RDONLY, 0600);
        if (fd < 0) throw std::runtime_error("Cannot open RAW cache");
        struct stat st{};
        if ((write && ftruncate(fd, static_cast<off_t>(bytes))) ||
            (!write && (fstat(fd, &st) || st.st_size != static_cast<off_t>(bytes)))) {
            close(fd); fd = -1; if (write) unlink(path);
            throw std::runtime_error("Invalid RAW cache size or not enough space");
        }
        data = CXO_TIMED("mmap", mmap(nullptr, bytes, write ? PROT_READ | PROT_WRITE : PROT_READ, MAP_SHARED, fd, 0));
        if (data == MAP_FAILED) { close(fd); fd = -1; if (write) unlink(path); throw std::runtime_error("Cannot map RAW cache"); }
    }
    ~Mapping() { if (data != MAP_FAILED) CXO_TIMED("munmap", munmap(data, bytes)); if (fd >= 0) close(fd); }
};
bool hasCameraCrop(const libraw_image_sizes_t &sizes) {
    const auto &crop = sizes.raw_inset_crops[0];
    return crop.cwidth > 0 && crop.cheight > 0 && crop.cleft >= sizes.left_margin && crop.ctop >= sizes.top_margin &&
            unsigned(crop.cleft - sizes.left_margin) + crop.cwidth <= sizes.width &&
            unsigned(crop.ctop - sizes.top_margin) + crop.cheight <= sizes.height;
}
bool validSize(int w, int h) { return w > 0 && h > 0 && uint64_t(w) * h <= 120'000'000ULL; }  // 120MP: covers 61MP (Sony A7R IV/V, Leica M11, Sigma fp L), 100-102MP (Hasselblad X2D / X2D II 100C, Fujifilm GFX 100 series), and >64MP bodies
}
extern "C" int cxo_raw_probe(const char *path) {
    int w, h;
    return cxo_raw_probe_size(path, &w, &h);
}
namespace {
std::mutex g_libraw_mutex;
}
extern "C" int cxo_raw_probe_size(const char *path, int *w, int *h) {
    if (!path || !w || !h) return 0;
    *w = *h = 0;
    try {
        std::lock_guard<std::mutex> guard(g_libraw_mutex);
        // LibRaw is ~750KB; secondary threads only have 512KB of stack, so it must live on the heap.
        auto holder = std::make_unique<LibRaw>(); LibRaw &raw = *holder;
        raw.imgdata.rawparams.max_raw_memory_mb = 1280;
        if (raw.open_file(path)) return 0;
        // Simulate the decode crop on this metadata-only instance before
        // LibRaw applies aspect ratio and display orientation.
        auto &sizes = raw.imgdata.sizes;
        if (raw.imgdata.idata.filters && hasCameraCrop(sizes)) {
            sizes.width = sizes.raw_inset_crops[0].cwidth;
            sizes.height = sizes.raw_inset_crops[0].cheight;
        }
        int colors, bps;
        raw.get_mem_image_format(w, h, &colors, &bps);
        if (*w <= 0 || *h <= 0) return 0;
        return raw.imgdata.idata.filters ? 1 : 2;
    } catch (...) { return 0; }
}
extern "C" int cxo_raw_decode_camera(const char *in, const char *out, cxo_raw_info *info, char *err, int errLen) {
    return cxo_raw_decode_cancellable(in, out, info, err, errLen, nullptr, nullptr);
}
extern "C" int cxo_raw_decode_cancellable(const char *in, const char *out, cxo_raw_info *info, char *err, int errLen,
                                           cxo_raw_cancel_fn cancelled, void *context) {
    Footprint footprint;
    footprint.cancelled = cancelled;
    footprint.context = context;
    bool created = false;
    if (err && errLen > 0) err[0] = 0;
    try {
        if (!in || !out || !info || !strcmp(in, out)) throw std::runtime_error("Invalid RAW cache path");
        std::lock_guard<std::mutex> guard(g_libraw_mutex);
        *info = {};
        auto holder = std::make_unique<CameraRaw>(); CameraRaw &raw = *holder;   // heap: see cxo_raw_probe
        footprint.checkCancellation();
        raw.set_progress_handler(Footprint::progress, &footprint);
        raw.imgdata.rawparams.max_raw_memory_mb = 1280;
        auto &p = raw.imgdata.params;
        p.use_camera_wb = 1; p.use_auto_wb = 0;
        p.output_color = 0; p.output_bps = 16;
        p.gamm[0] = 1; p.gamm[1] = 1;
        p.no_auto_bright = 1; p.bright = 1; p.highlight = 0;
        p.user_qual = 3; p.half_size = 0;
        // Keep LibRaw's default user_flip: cache pixels are already in display orientation.
#ifdef LIBRAW_FORCE_OPENMP
        omp_set_dynamic(0);
        const char *lcEnv = std::getenv("CXO_LIVECONTAINER");
        const char *ompThreadsEnv = std::getenv("OMP_NUM_THREADS");
        int threads = 3;
        if (lcEnv && lcEnv[0] == '1') {
            threads = 1;
        } else if (ompThreadsEnv && ompThreadsEnv[0] != '\0') {
            int parsed = std::atoi(ompThreadsEnv);
            if (parsed >= 1 && parsed <= 4) threads = parsed;
        }
        omp_set_num_threads(threads);
#endif
        check(CXO_TIMED("open_file", raw.open_file(in)), "RAW metadata");
        const auto sizes = raw.imgdata.sizes;
        info->raw_bps = raw.imgdata.color.raw_bps;
        info->raw_count = raw.imgdata.idata.raw_count;
        std::snprintf(info->model, sizeof(info->model), "%s", raw.imgdata.idata.model);
        std::snprintf(info->make, sizeof(info->make), "%s", raw.imgdata.idata.make);
        if (!raw.imgdata.idata.filters || !validSize(sizes.width, sizes.height))
            throw std::runtime_error("RAW exceeds supported Bayer/120MP range");
        const auto crop = sizes.raw_inset_crops[0];
        if (hasCameraCrop(sizes)) {
            p.cropbox[0] = crop.cleft - sizes.left_margin; p.cropbox[1] = crop.ctop - sizes.top_margin;
            p.cropbox[2] = crop.cwidth; p.cropbox[3] = crop.cheight;
        }
        check(CXO_TIMED("unpack", raw.unpack()), "RAW unpack");
        footprint.checkCancellation();
        footprint.record("unpacked");
        check(CXO_TIMED("dcraw_process", raw.dcraw_process()), "RAW develop");
        footprint.checkCancellation();
        footprint.record("developed");
        int w, h, colors, bps;
        raw.get_mem_image_format(&w, &h, &colors, &bps);
        if (!validSize(w, h) || colors != 3 || bps != 16) throw std::runtime_error("Unsupported developed RAW format");
        {
            CacheFile cache(out);
            created = true;
            CXO_TIMED("writeCameraCache", raw.writeCameraCache(cache.fd, w, h, footprint));
            cache.finish();
        }
        info->width = w; info->height = h;
        const auto &c = raw.imgdata.color;
        info->black = c.black; info->maximum_after_process = c.maximum; info->data_maximum = c.data_maximum;
        info->warnings = raw.imgdata.process_warnings;
        std::copy_n(c.cam_mul, 4, info->cam_mul); std::copy_n(c.pre_mul, 4, info->pre_mul);
        return 0;
    } catch (const std::exception &e) {
        if (created) unlink(out);
        if (err && errLen > 0) std::snprintf(err, errLen, "%s", e.what());
    } catch (...) {
        if (created) unlink(out);
        if (err && errLen > 0) std::snprintf(err, errLen, "RAW processing failed");
    }
    return -1;
}
extern "C" int cxo_raw_load_scaled(const char *path, int w, int h, int edge, uint16_t *out, int *outW, int *outH) {
    if (!path || !outW || !outH || !validSize(w, h)) return -1;
    const double scale = edge > 0 ? std::min(1.0, double(edge) / std::max(w, h)) : 1.0;
    const int dw = std::max(1, int(std::lround(w * scale))), dh = std::max(1, int(std::lround(h * scale)));
    *outW = dw; *outH = dh;
    if (!out) return 0;
    try {
        Mapping cache(path, size_t(w) * size_t(h) * 6, false);
        madvise(cache.data, cache.bytes, MADV_SEQUENTIAL);
        const auto *pixels = static_cast<const uint16_t *>(cache.data);
        auto scale = [&] {
            // Precompute exact integer box edges once for all stripes.
            std::vector<int> edges(dw + 1);
            for (int x = 0; x <= dw; ++x) edges[x] = int(int64_t(x) * w / dw);
            struct Work {
                const uint16_t *src;
                uint16_t *dst;
                const int *edges;
                int w, h, dw, dh, stripes;
            } work{pixels, out, edges.data(), w, h, dw, dh, 1};
            auto run = [](void *ctx, size_t index) {
                const auto &job = *static_cast<Work *>(ctx);
                const int begin = int(index * job.dh / job.stripes), end = int((index + 1) * job.dh / job.stripes);
                if (job.dw == job.w && job.dh == job.h) {
                    for (int y = begin; y < end; ++y) {
                        const auto *src = job.src + size_t(y) * job.w * 3;
                        auto *dst = job.dst + size_t(y) * job.dw * 4;
                        int x = 0;
#if defined(__aarch64__)
                        const uint16x8_t alpha = vdupq_n_u16(65535);
                        for (; x + 8 <= job.w; x += 8, src += 24, dst += 32) {
                            const auto rgb = vld3q_u16(src);
                            const uint16x8x4_t rgba = {rgb.val[0], rgb.val[1], rgb.val[2], alpha};
                            vst4q_u16(dst, rgba);
                        }
#endif
                        for (; x < job.w; ++x, src += 3, dst += 4) {
                            dst[0] = src[0]; dst[1] = src[1]; dst[2] = src[2]; dst[3] = 65535;
                        }
                    }
                    return;
                }
                for (int y = begin; y < end; ++y) {
                    const int y0 = int(int64_t(y) * job.h / job.dh), y1 = int(int64_t(y + 1) * job.h / job.dh);
                    auto *dstRow = job.dst + size_t(y) * job.dw * 4;
                    for (int x = 0; x < job.dw; ++x) {
                        const int x0 = job.edges[x], x1 = job.edges[x + 1];
                        const int bw = x1 - x0;
                        const uint64_t n = uint64_t(bw) * (y1 - y0);
                        auto *dst = dstRow + size_t(x) * 4;
                        if (n <= 65535) {
                            uint32_t rSum = 0, gSum = 0, bSum = 0;
#if defined(__aarch64__)
                            if (bw >= 4) {
                                uint32x4_t r = {}, g = {}, b = {};
                                for (int sy = y0; sy < y1; ++sy) {
                                    const auto *row = job.src + (size_t(sy) * job.w + x0) * 3;
                                    int left = bw;
                                    for (; left >= 8; left -= 8, row += 24) {
                                        const auto v = vld3q_u16(row);
                                        r = vpadalq_u16(r, v.val[0]); g = vpadalq_u16(g, v.val[1]); b = vpadalq_u16(b, v.val[2]);
                                    }
                                    if (left >= 4) {
                                        const auto v = vld3_u16(row);
                                        r = vaddw_u16(r, v.val[0]); g = vaddw_u16(g, v.val[1]); b = vaddw_u16(b, v.val[2]);
                                        left -= 4; row += 12;
                                    }
                                    for (; left > 0; --left, row += 3) { rSum += row[0]; gSum += row[1]; bSum += row[2]; }
                                }
                                rSum += vaddvq_u32(r); gSum += vaddvq_u32(g); bSum += vaddvq_u32(b);
                            } else
#endif
                            {
                                for (int sy = y0; sy < y1; ++sy) {
                                    const auto *row = job.src + (size_t(sy) * job.w + x0) * 3;
                                    for (int i = 0; i < bw; ++i, row += 3) { rSum += row[0]; gSum += row[1]; bSum += row[2]; }
                                }
                            }
                            const uint32_t n32 = uint32_t(n), half = n32 >> 1;
                            dst[0] = uint16_t((rSum + half) / n32);
                            dst[1] = uint16_t((gSum + half) / n32);
                            dst[2] = uint16_t((bSum + half) / n32);
                            dst[3] = 65535;
                        } else {
                            uint64_t sums[3] = {};
                            for (int sy = y0; sy < y1; ++sy) {
                                const auto *row = job.src + (size_t(sy) * job.w + x0) * 3;
                                for (int sx = x0; sx < x1; ++sx, row += 3) for (int c = 0; c < 3; ++c) sums[c] += row[c];
                            }
                            for (int c = 0; c < 3; ++c) dst[c] = uint16_t((sums[c] + n / 2) / n);
                            dst[3] = 65535;
                        }
                    }
                }
            };
#if defined(__APPLE__)
            if (uint64_t(w) * h >= 4'000'000 && dh >= 16) {
                work.stripes = std::min(dh, 32);
                dispatch_apply_f(work.stripes, DISPATCH_APPLY_AUTO, &work, run);
            } else
#endif
            run(&work, 0);
        };
        CXO_TIMED("scale", scale());
        return 0;
    } catch (...) { return -1; }
}
