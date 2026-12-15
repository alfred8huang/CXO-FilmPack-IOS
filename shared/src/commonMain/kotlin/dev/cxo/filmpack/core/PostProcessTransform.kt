package dev.cxo.filmpack.core

import kotlin.math.*

/** Independent CXO editing presets, not recovered DxO curves. */
enum class ToneCurvePreset { LINEAR, SOFT_CONTRAST, STRONG_CONTRAST, MATTE }

/** Pre-film creative controls. Temperature is relative, not RAW Kelvin.
 * Native FilmPack numeric equivalence has not been established. */
data class PostProcessSettings(
    val exposureEv: Float = 0f, val brightness: Int = 0, val contrast: Int = 0,
    val temperature: Int = 0, val tint: Int = 0, val hue: Int = 0,
    val saturation: Int = 0, val vibrance: Int = 0, val highlights: Int = 0,
    val shadows: Int = 0, val whites: Int = 0, val blacks: Int = 0,
    val curve: ToneCurvePreset = ToneCurvePreset.LINEAR,
) {
    init {
        require(exposureEv.isFinite() && exposureEv in -3f..3f)
        require(hue in -180..180)
        require(listOf(brightness,contrast,temperature,tint,saturation,vibrance,highlights,shadows,whites,blacks).all { it in -100..100 })
    }
    val isIdentity: Boolean get() = exposureEv == 0f && brightness == 0 && contrast == 0 &&
        temperature == 0 && tint == 0 && hue == 0 && saturation == 0 && vibrance == 0 &&
        highlights == 0 && shadows == 0 && whites == 0 && blacks == 0 && curve == ToneCurvePreset.LINEAR
}

/** Immutable 65-cubed perceptual editing LUT. Identity bypass is exact.
 * Preview/export share this transform; alpha is retained. This is CXO's first
 * independent implementation, not a recovered native development pipeline. */
class PostProcessTransform(val settings: PostProcessSettings) {
    private val grid by lazy { if (settings.isIdentity) FloatArray(0) else bake() }
    private val serialLinear = lazy {
        val encoded = grid
        FloatArray(encoded.size) { decode(encoded[it]) }
    }
    private var previewLinear: FloatArray? = null
    private val linearGrid get() = previewLinear ?: serialLinear.value

    // Called on the serial render worker. Each synchronous worker writes a
    // disjoint red slice, using the same arithmetic as the serial export LUT.
    internal fun prepareRawPreview(parallelFor: (Int, (Int) -> Unit) -> Unit) {
        val residual = rawResidual
        if (residual.settings.isIdentity || residual.previewLinear != null ||
            residual.serialLinear.isInitialized()) return
        residual.previewLinear = residual.bake(parallelFor)
    }

    /** Encoded RGB16 input for the ordinary RGB film entry. */
    fun applyRgb16InPlace(pixels: ShortArray) {
        if (settings.isIdentity) return
        require(pixels.size % 3 == 0)
        val result = FloatArray(3)
        for (i in pixels.indices step 3) {
            sample((pixels[i].toInt() and 65535) * (64f / 65535f),
                (pixels[i + 1].toInt() and 65535) * (64f / 65535f),
                (pixels[i + 2].toInt() and 65535) * (64f / 65535f), grid, result)
            for (c in 0..2) pixels[i + c] = (result[c] * 65535f).roundToInt().coerceIn(0, 65535).toShort()
        }
    }

    private val rawGains by lazy {
        val warmth = settings.temperature / 100.0
        val tint = settings.tint / 100.0
        val gains = doubleArrayOf(2.0.pow(.45 * warmth + .15 * tint),
            2.0.pow(-.30 * tint), 2.0.pow(-.45 * warmth + .15 * tint))
        val norm = .2126 * gains[0] + .7152 * gains[1] + .0722 * gains[2]
        DoubleArray(3) { 2.0.pow(settings.exposureEv.toDouble()) * gains[it] / norm }
    }
    private val rawResidual by lazy {
        cached(settings.copy(exposureEv = 0f, temperature = 0, tint = 0))
    }

    private class ScaledGains(val scaleBits: Long, val channels: Array<ShortArray>)
    private var scaledGains: ScaledGains? = null

    private fun gainsFor(sourceScale: Double): Array<ShortArray> {
        val bits = sourceScale.toRawBits()
        scaledGains?.takeIf { it.scaleBits == bits }?.let { return it.channels }
        val gains = rawGains
        val q15Scale = sourceScale * 32767.0
        val channels = Array(3) { c ->
            ShortArray(65536) { code ->
                val value = code * q15Scale * gains[c]
                Math.rint(value.coerceIn(0.0, 32767.0)).toInt().toShort()
            }
        }
        return ScaledGains(bits, channels).also { scaledGains = it }.channels
    }

    /** Scaled RGB16 cache -> Q15 film input. Restore decoder units, exposure and
     * relative WB in Double before the first clamp. */
    fun applyScaledLinearRgb16ToQ15(source: ShortArray, destination: ShortArray, sourceScale: Double) {
        require(source.size % 3 == 0 && destination.size == source.size)
        require(sourceScale.isFinite() && sourceScale > 0.0)
        if (source.isEmpty()) return
        val gains = gainsFor(sourceScale)
        for (i in source.indices step 3) {
            destination[i] = gains[0][source[i].toInt() and 65535]
            destination[i + 1] = gains[1][source[i + 1].toInt() and 65535]
            destination[i + 2] = gains[2][source[i + 2].toInt() and 65535]
        }
        rawResidual.applyLinearQ15InPlace(destination)
    }

    /**
     * Linear RAW development with decoder headroom. RGB ratios are preserved through the
     * shoulder, including when exposure or relative WB pushes a channel above display white.
     */
    fun applyExtendedLinearRgb(source: FloatArray, destination: FloatArray, decoderScale: Double) {
        require(source.size % 3 == 0 && destination.size == source.size)
        require(decoderScale.isFinite() && decoderScale > 0.0)
        val gains = rawGains
        val rGain = (decoderScale * gains[0]).toFloat()
        val gGain = (decoderScale * gains[1]).toFloat()
        val bGain = (decoderScale * gains[2]).toFloat()
        val residual = rawResidual
        val table = residual.linearGrid
        val result = FloatArray(3)
        val knee = .9f
        for (i in source.indices step 3) {
            val r = source[i] * rGain
            val g = source[i + 1] * gGain
            val b = source[i + 2] * bGain
            val peak = max(r, max(g, b))
            val scale = if (peak <= knee) 1f else {
                val excess = peak - knee
                (knee + excess / (1f + excess / (1f - knee))) / peak
            }
            destination[i] = r * scale
            destination[i + 1] = g * scale
            destination[i + 2] = b * scale
            if (table.isNotEmpty()) {
                residual.sample(linearCoordinate(destination[i]), linearCoordinate(destination[i + 1]),
                    linearCoordinate(destination[i + 2]), table, result)
                for (c in 0..2) destination[i + c] = result[c] + min(0f, destination[i + c])
            }
        }
    }

    /** Linear RAW Q15 input, before the native shoulder/film stage. */
    fun applyLinearQ15InPlace(pixels: ShortArray) {
        if (settings.isIdentity) return
        require(pixels.size % 3 == 0)
        val result = FloatArray(3)
        val table = linearGrid
        val coordinates = linearCoordinates
        for (i in pixels.indices step 3) {
            sample(coordinates[pixels[i].toInt().coerceIn(0, 32767)],
                coordinates[pixels[i + 1].toInt().coerceIn(0, 32767)],
                coordinates[pixels[i + 2].toInt().coerceIn(0, 32767)], table, result)
            for (c in 0..2) pixels[i + c] = (result[c] * 32767f).roundToInt().coerceIn(0, 32767).toShort()
        }
    }

    companion object {
        private val transforms = LinkedHashMap<PostProcessSettings, PostProcessTransform>()

        fun cached(settings: PostProcessSettings): PostProcessTransform {
            transforms[settings]?.let {
                transforms.remove(settings)
                transforms[settings] = it
                return it
            }
            val created = PostProcessTransform(settings)
            transforms[settings] = created
            while (transforms.size > 4) transforms.remove(transforms.keys.first())
            return created
        }

        private fun decode(x: Float): Float = if (x <= .04045f) x / 12.92f else ((x + .055f) / 1.055f).pow(2.4f)
        private fun linearCoordinate(value: Float): Float {
            val x = value.coerceIn(0f, 1f)
            return 64f * if (x <= .0031308f) 12.92f * x else 1.055f * x.pow(1f / 2.4f) - .055f
        }
        private val linearCoordinates by lazy {
            FloatArray(32768) { i -> linearCoordinate(i / 32767f) }
        }
    }

    fun applyArgbInPlace(pixels: IntArray, count: Int = pixels.size) {
        require(count in 0..pixels.size)
        if (settings.isIdentity) return
        val result = FloatArray(3)
        for (i in 0 until count) {
            val pixel = pixels[i]
            sample((pixel ushr 16 and 255) * (64f / 255f),
                (pixel ushr 8 and 255) * (64f / 255f), (pixel and 255) * (64f / 255f), grid, result)
            fun channel(c: Int) = (result[c] * 255f).roundToInt().coerceIn(0, 255)
            pixels[i] = (pixel and -0x1000000) or (channel(0) shl 16) or (channel(1) shl 8) or channel(2)
        }
    }
    private fun sample(rr: Float, gg: Float, bb: Float, table: FloatArray, result: FloatArray) {
        val r=min(rr.toInt(),63);val g=min(gg.toInt(),63);val b=min(bb.toInt(),63)
        val fr=rr-r;val fg=gg-g;val fb=bb-b
        val base=((r*65+g)*65+b)*3
        val sr=12675;val sg=195;val sb=3
        val p1:Int;val p2:Int;val f1:Float;val f2:Float;val f3:Float
        if(fr>=fg) {
            if(fg>=fb) {p1=base+sr;p2=p1+sg;f1=fr;f2=fg;f3=fb}
            else if(fr>=fb) {p1=base+sr;p2=p1+sb;f1=fr;f2=fb;f3=fg}
            else {p1=base+sb;p2=p1+sr;f1=fb;f2=fr;f3=fg}
        } else {
            if(fr>=fb) {p1=base+sg;p2=p1+sr;f1=fg;f2=fr;f3=fb}
            else if(fg>=fb) {p1=base+sg;p2=p1+sb;f1=fg;f2=fb;f3=fr}
            else {p1=base+sb;p2=p1+sg;f1=fb;f2=fg;f3=fr}
        }
        val end=base+sr+sg+sb
        for (c in 0..2) {
            result[c] = (table[base+c]+f1*(table[p1+c]-table[base+c])+f2*(table[p2+c]-table[p1+c])+f3*(table[end+c]-table[p2+c])).coerceIn(0f,1f)
        }
    }

    private fun bake(parallelFor: ((Int, (Int) -> Unit) -> Unit)? = null): FloatArray {
        val out=FloatArray(65*65*65*3)
        val gain=2.0.pow(settings.exposureEv.toDouble())
        val warmth=settings.temperature/100.0;val tint=settings.tint/100.0
        val gains=doubleArrayOf(2.0.pow(.45*warmth+.15*tint),2.0.pow(-.30*tint),2.0.pow(-.45*warmth+.15*tint))
        val norm=.2126*gains[0]+.7152*gains[1]+.0722*gains[2]
        val ch=Array(3) { FloatArray(65) }
        for(c in 0..2) for(i in 0..64) {
            val x=i/64.0
            val lin=if(x<=.04045) x/12.92 else ((x+.055)/1.055).pow(2.4)
            val v=(lin*gain*gains[c]/norm).coerceIn(0.0,1.0)
            ch[c][i]=(if(v<=.0031308) 12.92*v else 1.055*v.pow(1.0/2.4)-.055).toFloat()
        }
        val linear = parallelFor != null
        fun bakeSlice(ri: Int) {
            var index = ri * 65 * 65 * 3
            for(gi in 0..64) for(bi in 0..64) {
                var r=ch[0][ri];var g=ch[1][gi];var b=ch[2][bi]
                val y=.2126f*r+.7152f*g+.0722f*b;val delta=tone(y)-y
                r=(r+delta).coerceIn(0f,1f);g=(g+delta).coerceIn(0f,1f);b=(b+delta).coerceIn(0f,1f)
                if(settings.hue!=0 || settings.saturation!=0 || settings.vibrance!=0) {
                    val hi=max(r,max(g,b));val lo=min(r,min(g,b));val d=hi-lo;val light=(hi+lo)*.5f
                    var sat=if(d==0f) 0f else d/(1f-abs(2f*light-1f))
                    var h=when {d==0f->0f;hi==r->(g-b)/d+if(g<b) 6f else 0f;hi==g->(b-r)/d+2f;else->(r-g)/d+4f}/6f
                    h=((h+settings.hue/360f)%1f+1f)%1f
                    val s=settings.saturation/100f
                    sat=(sat*(1f+s)).coerceIn(0f,1f)
                    sat=(sat+settings.vibrance/100f*sat*(1f-sat)).coerceIn(0f,1f)
                    val chroma=(1f-abs(2f*light-1f))*sat;val hp=h*6f;val x=chroma*(1f-abs(hp%2f-1f));val m=light-chroma*.5f
                    when(hp.toInt()) {
                        0->{r=chroma;g=x;b=0f};1->{r=x;g=chroma;b=0f};2->{r=0f;g=chroma;b=x}
                        3->{r=0f;g=x;b=chroma};4->{r=x;g=0f;b=chroma};else->{r=chroma;g=0f;b=x}
                    }
                    r+=m;g+=m;b+=m
                }
                r=r.coerceIn(0f,1f);g=g.coerceIn(0f,1f);b=b.coerceIn(0f,1f)
                if (linear) {
                    r=decode(r);g=decode(g);b=decode(b)
                }
                out[index++]=r;out[index++]=g;out[index++]=b
            }
        }
        if (parallelFor == null) for (ri in 0..64) bakeSlice(ri)
        else parallelFor(65, ::bakeSlice)
        return out
    }
    private fun tone(input:Float):Float {
        val x=input.coerceIn(0f,1f);val low=(1f-x)*(1f-x);val high=x*x
        var v=x+settings.brightness/100f*.65f*x*(1f-x)
        v+=settings.shadows/100f*.85f*x*low
        v+=settings.highlights/100f*.85f*(1f-x)*high
        v+=settings.blacks/100f*.20f*low*low
        v+=settings.whites/100f*.20f*high*high
        v=v.coerceIn(0f,1f)
        v+=settings.contrast/100f*.45f*(v-.5f)*(1f-4f*(v-.5f)*(v-.5f))
        v=v.coerceIn(0f,1f)
        return when(settings.curve) {
            ToneCurvePreset.LINEAR->v
            ToneCurvePreset.SOFT_CONTRAST->v+.20f*(v-.5f)*(1f-4f*(v-.5f)*(v-.5f))
            ToneCurvePreset.STRONG_CONTRAST->v+.45f*(v-.5f)*(1f-4f*(v-.5f)*(v-.5f))
            ToneCurvePreset.MATTE->.06f+.90f*v
        }.coerceIn(0f,1f)
    }
}
