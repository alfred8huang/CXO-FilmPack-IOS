@file:OptIn(kotlinx.cinterop.ExperimentalForeignApi::class, kotlinx.cinterop.BetaInteropApi::class)

package dev.cxo.filmpack.engine

import dev.cxo.filmpack.core.NativeGrain8Geometry
import dev.cxo.filmpack.core.PostProcessSettings
import dev.cxo.filmpack.core.ToneCurvePreset
import dev.cxo.filmpack.core.openFileSource
import kotlinx.cinterop.*
import platform.posix.memcpy
import kotlinx.cinterop.addressOf
import kotlinx.cinterop.convert
import kotlinx.cinterop.readBytes
import kotlinx.cinterop.reinterpret
import kotlinx.cinterop.usePinned
import platform.Foundation.NSData
import platform.Foundation.create

// dispatch_apply joins all slices before the cache is published.
fun prepareRawPreviewLut(post: PostEditingSettings) {
    val settings = post.development
    if (settings.copy(exposureEv = 0f, temperature = 0, tint = 0).isIdentity) return
    dev.cxo.filmpack.core.PostProcessTransform.cached(settings).prepareRawPreview { count, slice ->
        platform.darwin.dispatch_apply(count.toULong(), platform.darwin.dispatch_get_global_queue(0, 0u)) {
            slice(it.toInt())
        }
    }
}

/** Bundle/asset directory on disk, e.g. the app's `Assets` folder. */
class FileAssetProvider(private val root: String) : AssetProvider {
    override fun read(path: String): ByteArray {
        val source = openFileSource("$root/$path")
        try { return source.read(0, source.size.toInt()) } finally { source.close() }
    }
}

@Throws(Throwable::class)
fun makeEngine(assetsRoot: String, grainPackPath: String?): FilmEngine = FilmEngine(FileAssetProvider(assetsRoot), grainPackPath)

private fun NSData.toBytes(expected: Int): ByteArray {
    require(length.toInt() == expected) { "Pixel buffer has ${length} bytes, expected $expected" }
    return bytes!!.reinterpret<ByteVar>().readBytes(expected)
}

private fun ByteArray.toNSData(): NSData =
    if (isEmpty()) NSData() else usePinned { NSData.create(bytes = it.addressOf(0), length = size.convert()) }

/** RGBA8 (R,G,B,A byte order) in, opaque RGBA8 out, for rows [top, top+rows). Safe to call concurrently. */
@Throws(Throwable::class)
fun renderBand(job: RenderJob, rgba: NSData, top: Int, rows: Int): NSData {
    val bytes = rgba.toBytes(job.width * rows * 4)
    val count = job.width * rows
    val argb = IntArray(count) { i ->
        val o = i * 4
        ((bytes[o + 3].toInt() and 255) shl 24) or ((bytes[o].toInt() and 255) shl 16) or
            ((bytes[o + 1].toInt() and 255) shl 8) or (bytes[o + 2].toInt() and 255)
    }
    val out = job.renderBand(argb, top, rows)
    return out.toOpaqueRgba()
}

private fun IntArray.toOpaqueRgba(): NSData {
    val result = ByteArray(size * 4)
    for (i in indices) {
        val p = this[i]; val o = i * 4
        result[o] = (p shr 16).toByte(); result[o + 1] = (p shr 8).toByte(); result[o + 2] = p.toByte(); result[o + 3] = 255.toByte()
    }
    return result.toNSData()
}

@Throws(Throwable::class)
fun renderBand16(job: RenderJob, rgba16: NSData, top: Int, rows: Int): NSData {
    val count = job.width * rows
    val bytes = rgba16.toBytes(count * 8)
    val rgb = ShortArray(count * 3)
    for (i in 0 until count) {
        val o = i * 8; val d = i * 3
        rgb[d] = ((bytes[o].toInt() and 255) or ((bytes[o + 1].toInt() and 255) shl 8)).toShort()
        rgb[d + 1] = ((bytes[o + 2].toInt() and 255) or ((bytes[o + 3].toInt() and 255) shl 8)).toShort()
        rgb[d + 2] = ((bytes[o + 4].toInt() and 255) or ((bytes[o + 5].toInt() and 255) shl 8)).toShort()
    }
    val out = job.renderBandRgb16(rgb, top, rows)
    return out.toOpaqueRgba()
}

private fun NSData.toRgbFloat(count: Int): FloatArray {
    val data = toBytes(count * 16)
    val rgb = FloatArray(count * 3)
    for (i in 0 until count) {
        for (c in 0..2) {
            val o = i * 16 + c * 4
            val bits = (data[o].toInt() and 255) or ((data[o + 1].toInt() and 255) shl 8) or
                ((data[o + 2].toInt() and 255) shl 16) or (data[o + 3].toInt() shl 24)
            rgb[i * 3 + c] = Float.fromBits(bits)
        }
    }
    return rgb
}

/** Little-endian Float32 RGBA in linear ROMM RGB, alpha ignored. */
@Throws(Throwable::class)
fun renderBandFloat(job: RenderJob, rgbaFloat: NSData, top: Int, rows: Int): NSData =
    job.renderBandRgbFloat(rgbaFloat.toRgbFloat(job.width * rows), top, rows).toOpaqueRgba()

@Throws(Throwable::class)
fun prepareJob(
    engine: FilmEngine, width: Int, height: Int, film: FilmChoice, intensity: Int,
    grain: GrainSettings, post: PostEditingSettings, loadTexture: (String) -> Texture,
): RenderJob = engine.prepare(width, height, film, intensity, grain, post, loadTexture)

fun filmsOf(engine: FilmEngine): List<FilmChoice> = engine.films

@Throws(Throwable::class)
fun makeTexture(rgba: NSData, width: Int, height: Int): Texture {
    val bytes = rgba.toBytes(width * height * 4)
    val pixels = IntArray(width * height) { i ->
        val o = i * 4
        ((bytes[o + 3].toInt() and 255) shl 24) or ((bytes[o].toInt() and 255) shl 16) or
            ((bytes[o + 1].toInt() and 255) shl 8) or (bytes[o + 2].toInt() and 255)
    }
    return Texture(pixels, width, height)
}

@Throws(Throwable::class)
fun makeGrainSettings(enabled: Boolean, identifier: String, intensity: Int, format: Int, manualSize: Float, seed: Long): GrainSettings =
    GrainSettings(enabled, identifier, intensity.coerceIn(0, 200),
        NativeGrain8Geometry.Format.entries[format.coerceIn(0, NativeGrain8Geometry.Format.entries.size - 1)],
        manualSize.takeIf { it.isFinite() }?.coerceIn(.5f, 5f) ?: 1f, seed.coerceIn(0, 0xFFFFFFFFL))

fun grainFormatNames(): List<String> = NativeGrain8Geometry.Format.entries.map { it.name }
fun toneCurveNames(): List<String> = ToneCurvePreset.entries.map { it.name }
fun edgePositionNames(): List<String> = EdgePosition.entries.map { it.name }

@Throws(Throwable::class)
fun makePostSettings(
    exposureEv: Float, brightness: Int, contrast: Int, temperature: Int, tint: Int, hue: Int,
    saturation: Int, vibrance: Int, highlights: Int, shadows: Int, whites: Int, blacks: Int, curve: Int,
    edgeId: String, edgeIntensity: Int, edgePosition: Int, edgeSeed: Long,
): PostEditingSettings {
    fun v(x: Int) = x.coerceIn(-100, 100)
    return PostEditingSettings(
        PostProcessSettings(
            exposureEv = exposureEv.takeIf { it.isFinite() }?.coerceIn(-3f, 3f) ?: 0f,
            brightness = v(brightness), contrast = v(contrast), temperature = v(temperature), tint = v(tint),
            hue = hue.coerceIn(-180, 180), saturation = v(saturation), vibrance = v(vibrance),
            highlights = v(highlights), shadows = v(shadows), whites = v(whites), blacks = v(blacks),
            curve = ToneCurvePreset.entries[curve.coerceIn(0, ToneCurvePreset.entries.size - 1)],
        ),
        EdgeDefectSettings(edgeId, edgeIntensity.coerceIn(0, 100),
            EdgePosition.entries[edgePosition.coerceIn(0, EdgePosition.entries.size - 1)], edgeSeed),
    )
}


@Throws(Throwable::class)
fun rawSupportsCamera(engine: FilmEngine, model: String, make: String): Boolean = engine.raw.supportsCamera(model, make)

@Throws(Throwable::class)
fun prepareRawJob(
    engine: FilmEngine, path: String, fullW: Int, fullH: Int, model: String, make: String,
    rawBps: Int, maximumAfterProcess: Int, camMul0: Float, camMul1: Float, camMul2: Float, camMul3: Float,
    width: Int, height: Int, film: FilmChoice?, intensity: Int, grain: GrainSettings,
    post: PostEditingSettings, preview: Boolean, cancelled: () -> Boolean, loadTexture: (String) -> Texture,
): RenderJob = engine.prepareCameraRaw(
    RawSource(path, fullW, fullH, model, make, rawBps, maximumAfterProcess, floatArrayOf(camMul0, camMul1, camMul2, camMul3)),
    width, height, film, intensity, grain, post, preview, cancelled, loadTexture)

/** Linear Float32 ROMM RGB direct entry into the shared RAW film core. */
@Throws(Throwable::class)
fun prepareLinearRawJob(
    engine: FilmEngine, sourceId: String, width: Int, height: Int,
    temperatureKelvin: Float, exposureBiasEv: Float,
    decoderRecoveryEv: Float, sampleRgbaFloat: NSData?, sampleWidth: Int, sampleHeight: Int,
    film: FilmChoice?, intensity: Int, grain: GrainSettings,
    post: PostEditingSettings, loadTexture: (String) -> Texture,
): RenderJob {
    val sampleRgb = sampleRgbaFloat?.toRgbFloat(sampleWidth * sampleHeight)
    return engine.prepareLinearRaw(
        sourceId = sourceId,
        width = width,
        height = height,
        temperatureKelvin = temperatureKelvin,
        exposureBiasEv = exposureBiasEv,
        matrix = null,
        decoderRecoveryEv = decoderRecoveryEv,
        sampleRgb = sampleRgb,
        film = film,
        intensity = intensity,
        grain = grain,
        post = post,
        loadTexture = loadTexture,
    )
}

// Swift owns both buffers for the duration of this synchronous call. No pointer escapes.
@Throws(Throwable::class)
fun rawTile(job: RenderJob, input: COpaquePointer, inputBytes: Int, channels: Int,
            linear: Boolean, top: Int, rows: Int, wide: Boolean, preFilm: Boolean, dest: COpaquePointer, capacity: Int) {
    require(rows in 1..job.height && top in 0..job.height-rows && job.width in 1..32768)
    require(channels == 4 || (!linear && channels == 3))
    val count = job.width * rows
    require(count in 1..Int.MAX_VALUE/16)
    val display8 = job.displayInput && !linear && channels == 4 && inputBytes == count*4
    require(display8 || inputBytes == count * channels * (if (linear) 4 else 2))
    require(capacity >= count * (if (preFilm) 6 else if (wide) 12 else 4))
    if (linear) {
        val src = input.reinterpret<FloatVar>()
        val rgb = job.inputFloat(count * 3)
        for (i in 0 until count) {
            rgb[3*i] = src[4*i]
            rgb[3*i+1] = src[4*i+1]
            rgb[3*i+2] = src[4*i+2]
        }
    } else {
        val rgb = job.input16(count * 3)
        if (display8) {
            val src = input.reinterpret<UByteVar>()
            for (i in 0 until count) for (c in 0..2) rgb[3*i+c] = (src[4*i+c].toInt()*257).toShort()
        } else if (channels == 3) rgb.usePinned { memcpy(it.addressOf(0), input, inputBytes.convert()) }
        else {
            val src = input.reinterpret<ShortVar>()
            for (i in 0 until count) {
                rgb[3*i] = src[4*i]
                rgb[3*i+1] = src[4*i+1]
                rgb[3*i+2] = src[4*i+2]
            }
        }
    }
    if (preFilm) {
        job.filmInput(linear, rows).usePinned { memcpy(dest, it.addressOf(0), (count * 6).convert()) }
    } else if (wide) {
        job.wideBand(linear, top, rows).usePinned { memcpy(dest, it.addressOf(0), (count * 12).convert()) }
    } else {
        val out = if (linear) job.renderBandRgbFloat(job.inputFloat(count*3), top, rows)
                  else job.renderBandRgb16(job.input16(count*3), top, rows)
        val bytes = dest.reinterpret<ByteVar>()
        for (i in out.indices) {
            val p = out[i]
            bytes[i*4] = (p shr 16).toByte()
            bytes[i*4+1] = (p shr 8).toByte()
            bytes[i*4+2] = p.toByte()
            bytes[i*4+3] = -1
        }
    }
}

@Throws(Throwable::class)
fun filmMetalParameters(job: RenderJob): NSData? {
    val floats = job.filmParameters() ?: return null
    return floats.usePinned { NSData.create(bytes = it.addressOf(0), length = (floats.size*4).convert()) }
}

fun canUseMetal(job: RenderJob): Boolean = job.supportsMetalOutput &&
    (!job.displayInput || job.metalGrain != null || job.rgbTables() != null)

// Copy the original 65³ grid directly into shared Metal storage, with no NSData staging.
@Throws(Throwable::class)
fun rgbMetalSize(job: RenderJob): Int = job.rgbTables()?.sumOf { it.size*4 } ?: 0

@Throws(Throwable::class)
fun copyRgbMetal(job: RenderJob, dest: COpaquePointer, capacity: Int) {
    val tables = requireNotNull(job.rgbTables())
    require(capacity == tables.sumOf { it.size*4 })
    var offset = 0
    for (table in tables) {
        table.usePinned { memcpy(dest.reinterpret<ByteVar>() + offset, it.addressOf(0), (table.size*4).convert()) }
        offset += table.size*4
    }
}

fun grainMetalSize(job: RenderJob): Int = job.metalGrain?.metalByteCount ?: 0

@Throws(Throwable::class)
fun copyGrainMetal(job: RenderJob, dest: COpaquePointer, capacity: Int) {
    val grain = requireNotNull(job.metalGrain)
    require(capacity == grain.metalByteCount)
    grain.withMetalPatch(job.width) { header, pixels ->
        val bytes = header.size*4
        header.usePinned { memcpy(dest, it.addressOf(0), bytes.convert()) }
        pixels.usePinned { memcpy(dest.reinterpret<ByteVar>() + bytes, it.addressOf(0), pixels.size.convert()) }
    }
}
