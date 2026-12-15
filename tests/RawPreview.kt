import dev.cxo.filmpack.core.*
import dev.cxo.filmpack.engine.*
import kotlin.time.TimeSource
import kotlin.math.abs
import kotlin.coroutines.cancellation.CancellationException

// Run on the LibRaw RGB16 cache for Hasselblad X2D II 100C 0512413224.3fr.
fun main(args: Array<String>) {
    val engine = FilmEngine(FileAssetProvider("Assets"))
    val raw = engine.raw
    val film = engine.films.first { it.id == "ColorModeArgentiqueKodakPortra400" }
    val src = RawSource(args.single(), 8842, 11904, "X2D II 100C", "Hasselblad",
        16, 60669, floatArrayOf(2.71155f, 1f, 1.69009f, 0f))
    val settings = listOf(PostProcessSettings(highlights = -50), PostProcessSettings(contrast = 35),
        PostProcessSettings(saturation = 40), PostProcessSettings(shadows = 50),
        PostProcessSettings(brightness = 20), PostProcessSettings(whites = -35),
        PostProcessSettings(blacks = 20), PostProcessSettings(hue = 25),
        PostProcessSettings(vibrance = 45), PostProcessSettings(curve = ToneCurvePreset.STRONG_CONTRAST))
    // Nonzero intents and unsigned highlights, independent of the photo histogram.
    val base = RawColorIntentEstimator.meanDownsampleRgb16(640, 640, { _, row ->
        for (i in row.indices step 3) row[i] = 65535.toShort()
    }, { false })
    check(base.width == 320 && base.pixels[0].toInt() == -1)
    val identity = floatArrayOf(1f,0f,0f,0f,1f,0f,0f,0f,1f)
    val red = ShortArray(base.pixels.size)
    PostProcessTransform(PostProcessSettings()).applyScaledLinearRgb16ToQ15(base.pixels, red, 1.0 / 65535)
    val saturated = RawColorIntentEstimator.estimateIntentsSampledQ15(red, identity, 0f, identity)
    check(RawColorIntentEstimator.throughNativePercent(saturated.rendering!!) > 0f)
    check(RawColorIntentEstimator.throughNativePercent(saturated.scalesAndFilter!!) > 0f)
    // Compare both orders on a saturated constant field. All channels
    // within each averaging window are identical, so both must agree.
    val bright = PostProcessTransform(PostProcessSettings(highlights = -25))
    val exactRed = RawColorIntentEstimator.meanDownsampleQ15(640, 640, { _, row ->
        val input = ShortArray(row.size)
        for (i in input.indices step 3) input[i] = 65535.toShort()
        bright.applyScaledLinearRgb16ToQ15(input, row, 1.0 / 65535)
    })
    bright.applyScaledLinearRgb16ToQ15(base.pixels, red, 1.0 / 65535)
    check(exactRed.pixels.contentEquals(red))
    val brightIntents = RawColorIntentEstimator.estimateIntentsSampledQ15(red, identity, 0f, identity)
    check(RawColorIntentEstimator.throughNativePercent(brightIntents.rendering!!) > 0f)
    var polls = 0
    try {
        raw.sampleFor(src, settings.first(), { ++polls >= 12 }, true)
        error("Expected cancellation")
    } catch (_: CancellationException) { check(polls == 12) }
    fun measure(s: PostProcessSettings, preview: Boolean): Pair<Double, List<Float>> {
        val post = PostEditingSettings(s)
        val start = TimeSource.Monotonic.markNow()
        if (preview) prepareRawPreviewLut(post)
        engine.prepareCameraRaw(src, 1485, 2000, film, 100, GrainSettings(), post, preview, { false }) { error("texture") }
        val ms = start.elapsedNow().inWholeMicroseconds / 1000.0
        val rendering = raw.renderingIntent(src, s, { false }, preview)
        val color = raw.colorIntent(src, film, 100, s, { false }, preview)
        return ms to listOf(rendering, color)
    }
    println("cold " + measure(PostProcessSettings(), true))
    val fast = settings.mapIndexed { i, s ->
        measure(s, true).also { println("preview $i $it") }
    }
    check(fast.maxOf { it.first } < 30.0) { "Warm preparation exceeded 30 ms: $fast" }
    // Compare fused parallel and serial LUTs on a spread of Q15 inputs.
    for (s in settings) {
        val reference = ShortArray(32768 * 3) { ((it * 7919) and 32767).toShort() }
        val actual = reference.copyOf()
        PostProcessTransform(s).applyLinearQ15InPlace(reference)
        prepareRawPreviewLut(PostEditingSettings(s))
        PostProcessTransform.cached(s).applyLinearQ15InPlace(actual)
        check(reference.contentEquals(actual))
    }
    var worst = 0f
    for ((i, s) in settings.withIndex()) {
        val exact = measure(s, false)
        val delta = exact.second.zip(fast[i].second).maxOf { abs(it.first - it.second) }
        worst = maxOf(worst, delta)
        println("exact $i $exact delta=$delta")
        check(fast[i].first < exact.first / 5)
    }
    println("max delta=$worst")
    check(worst <= .01001f)
}
