@file:OptIn(kotlinx.cinterop.ExperimentalForeignApi::class)
import dev.cxo.filmpack.core.*
import dev.cxo.filmpack.engine.*
import kotlinx.cinterop.*

// Compile alongside tools/regression/Replay.kt. Exercise the additive bridge
// before any optional model or geometric edit, independent of the GPU driver.
fun checkHooks(engine: FilmEngine,raw:ByteArray,linear:Boolean,job:RenderJob,film:FilmChoice?,grain:GrainSettings,
               cpu:ByteArray,w:Int,h:Int,stride:Int){
    val hook=PhotoHooks(job,"Assets")
    hook.effects(engine,film,grain,PostEditingSettings(),w,h){error("texture")}
    for(top in listOf(0,128,h-3)){
        val n=w*3
        val codes=ShortArray(n*3)
        raw.usePinned{src->codes.usePinned{dst->
            hook.capture(src.addressOf(top*w*stride),stride,linear,top,3,dst.addressOf(0))
        }}
        val pixels=FloatArray(codes.size){codes[it]/32767f}
        val result=ByteArray(n*4)
        pixels.usePinned{p->
            hook.filmBand(p.addressOf(0),n)
            result.usePinned{hook.finishBand(p.addressOf(0),top,3,it.addressOf(0))}
        }
        check(result.indices.all{ result[it]==cpu[top*w*4+it] }){"hook mismatch at row $top"}
    }
}
