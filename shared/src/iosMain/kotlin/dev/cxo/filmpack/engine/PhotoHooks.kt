@file:OptIn(kotlinx.cinterop.ExperimentalForeignApi::class)
package dev.cxo.filmpack.engine

import dev.cxo.filmpack.core.*
import kotlinx.cinterop.*
import kotlin.math.roundToInt

// The RAW capture boundary feeds denoise before film. Display inputs enter
// geometry after their normal development and film transform.
class PhotoHooks(job: RenderJob, root: String) {
    private val plan = job
    private val assets = FileAssetProvider(root)
    private val icc by lazy {
        FixedWideGamutToSrgb.read(assets.read("films/output-cmm/widegamut-to-srgb.lcmsbin"))
    }
    private var displayOutput: RenderJob? = null
    private var grain: PhotoGrainLayer? = null
    private var edge: PostEditingRenderer? = null
    private var width = job.width

    @Throws(Throwable::class)
    fun capture(input: COpaquePointer, stride: Int, linear: Boolean, top: Int, rows: Int, dest: COpaquePointer) {
        val stage = requireNotNull(plan.metal)
        val n = plan.width*rows
        require(stride == (if(linear) 16 else 8) || (!linear && stride==6))
        if(stage.rgb!=null || stage.renderer!=null) {
            rawTile(plan,input,n*stride,if(stride==6)3 else 4,linear,top,rows,true,true,dest,n*6)
        } else {
            // The normal filmInput entry requires a selected film.
            stage.capture=true
            try {
                val scratch=FloatArray(n*3)
                scratch.usePinned { rawTile(plan,input,n*stride,if(stride==6)3 else 4,linear,top,rows,true,false,it.addressOf(0),n*12) }
                requireNotNull(stage.pixels).usePinned { platform.posix.memcpy(dest,it.addressOf(0),(n*6).convert()) }
            } finally { stage.capture=false; stage.pixels=null }
        }
    }

    @Throws(Throwable::class)
    fun filmBand(buffer: COpaquePointer, count: Int) {
        val stage = requireNotNull(plan.metal)
        val p=buffer.reinterpret<FloatVar>()
        val a=ShortArray(count*3){ (p[it].coerceIn(0f,1f)*32767f).roundToInt().toShort() }
        val b=ShortArray(a.size)
        val rgb=stage.rgb
        val hsv=stage.renderer
        when {
            rgb!=null -> rgb.renderQ15(a,b,stage.intensity)
            hsv!=null -> hsv.renderQ15(a,b,stage.intensity)
            else -> RawOriginalTone.renderQ15(a,b)
        }
        for(i in b.indices) p[i]=b[i].toInt()/32767f
    }

    @Throws(Throwable::class)
    fun effects(engine: FilmEngine, film: FilmChoice?, settings: GrainSettings, post: PostEditingSettings,
                w: Int, h: Int, intensity: Int = 0, load: (String)->Texture) {
        width=w
        if (plan.displayInput) {
            // Reuse the normal display output stage, including zero-strength sRGB bypass.
            displayOutput = engine.prepare(w, h, requireNotNull(film), intensity, settings, post, load)
            return
        }
        grain=film?.let { engine.grainLayer(settings,it,w,h) }
        edge=if(post.edge.id.isEmpty() || post.edge.intensity==0) null else PostEditingRenderer(assets,load,post,w,h)
    }

    @Throws(Throwable::class)
    fun finishBand(input: COpaquePointer, top: Int, rows: Int, dest: COpaquePointer) {
        val p=input.reinterpret<FloatVar>()
        val a=FloatArray(width*rows*3){p[it].coerceIn(0f,1f)}
        val output = displayOutput
        val argb = if (output != null) {
            output.finishOutput(a, null, top, rows)
        } else {
            grain?.renderSourceLayout(a,a,width,0,top)
            icc.render(a,a)
            fun byte(i:Int)=(a[i]*255f).roundToInt().coerceIn(0,255)
            IntArray(width*rows){ -16777216 or (byte(it*3) shl 16) or (byte(it*3+1) shl 8) or byte(it*3+2) }
                .also { edge?.apply(it,top) }
        }
        val bytes=dest.reinterpret<ByteVar>()
        for(i in argb.indices){
            val v=argb[i]
            bytes[i*4]=(v shr 16).toByte()
            bytes[i*4+1]=(v shr 8).toByte()
            bytes[i*4+2]=v.toByte()
            bytes[i*4+3]=-1
        }
    }
}

@Throws(Throwable::class)
fun makePhotoHooks(job: RenderJob, root: String)=PhotoHooks(job,root)
