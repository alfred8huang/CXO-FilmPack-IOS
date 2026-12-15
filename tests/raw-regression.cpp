// Host-only oracle. Whole-image allocations are intentionally confined to tests.
#include "../native/cxo_raw.cpp"
#include <cassert>
#include <chrono>
#include <cstdlib>

static void checkScale(const char *path, const std::vector<uint16_t>& rgb, int w, int h) {
    for (int edge : {0, 180, 360, 1024, 2000, 1}) {
        int dw, dh;
        assert(!cxo_raw_load_scaled(path, w, h, edge, nullptr, &dw, &dh));
        assert(std::max(dw, dh) == (edge ? edge : std::max(w, h)));
        std::vector<uint16_t> rgba(dw * dh * 4);
        assert(!cxo_raw_load_scaled(path, w, h, edge, rgba.data(), &dw, &dh));
        for (int y = 0; y < dh; ++y) for (int x = 0; x < dw; ++x) {
            uint64_t sums[3] = {}, n = 0;
            for (int j = y*h/dh; j < (y+1)*h/dh; ++j)
                for (int i = x*w/dw; i < (x+1)*w/dw; ++i) {
                    for (int c = 0; c < 3; ++c) sums[c] += rgb[(j*w+i)*3+c];
                    ++n;
                }
            auto pixel = &rgba[(y*dw+x)*4];
            for (int c = 0; c < 3; ++c) assert(pixel[c] == (sums[c]+n/2)/n);
            assert(pixel[3] == 65535);
        }
    }
}

int main(int argc, char **argv) {
    if (argc == 3) {
        int w, h;
        assert(cxo_raw_probe_size(argv[1], &w, &h) == 1 && w > 0 && h > 0);
        cxo_raw_info info{};
        char error[512]{};
        if (std::getenv("CXO_TEST_CANCEL")) {
            // Cancel after the first cache band was written. The next call must be able to
            // create the same output path with O_EXCL, with no stale partial file.
            auto cancel = [](void *ctx) -> int {
                struct stat st{};
                return !stat(static_cast<const char *>(ctx), &st) && st.st_size > 0;
            };
            assert(cxo_raw_decode_cancellable(argv[1], argv[2], &info, error, sizeof(error), cancel, argv[2]) != 0);
            assert(strstr(error, "cancelled") && access(argv[2], F_OK) != 0);
            puts("PASS: cancelled RAW removed partial cache");
        }
        const auto start = std::chrono::steady_clock::now();
        if (cxo_raw_decode_camera(argv[1], argv[2], &info, error, sizeof(error))) {
            std::fprintf(stderr, "%s\n", error);
            return 1;
        }
        assert(w == info.width && h == info.height);
        for (int edge : {360, 2000}) {
            int dw = 0, dh = 0;
            assert(cxo_raw_load_scaled(argv[2], info.width, info.height, edge, nullptr, &dw, &dh) == 0);
            assert(dw > 0 && dh > 0 && std::max(dw, dh) == std::min(edge, std::max(info.width, info.height)));
            std::vector<uint16_t> rgba(size_t(dw) * size_t(dh) * 4);
            assert(cxo_raw_load_scaled(argv[2], info.width, info.height, edge, rgba.data(), &dw, &dh) == 0);
            assert(rgba[3] == 65535 && rgba[(size_t(dh / 2) * size_t(dw) + size_t(dw / 2)) * 4 + 3] == 65535);
        }
        const auto elapsed = std::chrono::steady_clock::now() - start;
        std::printf("%s / %s probe %dx%d, cache %dx%d, scaled 360/2000 OK, %.3fs\n",
                    info.make, info.model, w, h, info.width, info.height,
                    std::chrono::duration<double>(elapsed).count());
        return 0;
    }
    assert(argc == 2);
#ifdef LIBRAW_FORCE_OPENMP
    int threads = 0;
    omp_set_dynamic(0);
    omp_set_num_threads(3);
#pragma omp parallel reduction(+:threads)
    threads += 1;
    assert(threads == 3);
    int width = -1, height = -1;
    assert(!cxo_raw_probe_size(argv[1], &width, &height));
    assert(width == 0 && height == 0);
    puts("PASS: OpenMP team of three and missing file probe");
#endif
    auto raw = std::make_unique<CameraRaw>();
    auto &d = raw->imgdata;
    d.progress_flags = LIBRAW_PROGRESS_PRE_INTERPOLATE;
    d.idata.colors = 3;
    d.params.output_bps = 16;
    d.params.no_auto_bright = 1;
    d.params.bright = d.params.gamm[0] = d.params.gamm[1] = 1;
    constexpr int W = 4013, H = 1001;
    d.sizes.width = W;
    d.sizes.height = H;
    d.image = static_cast<ushort (*)[4]>(calloc(W*H, sizeof(*d.image)));
    for (int i = 0; i < W*H; ++i)
        for (int c = 0; c < 4; ++c) d.image[i][c] = i*7919u + c*31u;
    Footprint footprint;
    for (int lut : {0, 1}) for (int flip = 0; flip < 8; ++flip) {
        d.sizes.flip = flip;
        for (int i = 0; i < 65536; ++i) d.color.curve[i] = lut ? 65535-i : i;
        int w = flip & 4 ? H : W, h = flip & 4 ? W : H;
        std::vector<uint16_t> ref(w*h*3), got(ref.size());
        assert(!raw->copy_mem_image(ref.data(), w*6, 0));
        int fd = open(argv[1], O_RDWR|O_CREAT|O_TRUNC, 0600);
        assert(fd >= 0);
        raw->writeCameraCache(fd, w, h, footprint);
        assert(lseek(fd, 0, SEEK_CUR) == w*h*6);
        assert(pread(fd, got.data(), w*h*6, 0) == w*h*6);
        close(fd);
        assert(got == ref);
        if (flip == 0 || flip == 6) checkScale(argv[1], ref, w, h);
    }
    puts("PASS: 16 RGB16 cache comparisons, 24 RGBA16 scale comparisons");
}
