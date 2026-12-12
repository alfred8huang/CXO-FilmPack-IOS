@file:OptIn(kotlinx.cinterop.ExperimentalForeignApi::class)
import dev.cxo.filmpack.core.*
import dev.cxo.filmpack.engine.*
import kotlinx.cinterop.*
import platform.posix.*

fun main(args:Array<String>){
    val root=args[0]
    val engine=FilmEngine(FileAssetProvider("Assets"))
    val film=engine.films.first{it.id=="ColorModeArgentiqueKodakPortra400"}
    val source=RawSource(root,9504,6336,"ILCE-7RM5","Sony",14,15871,floatArrayOf(2645f,1024f,1721f,1024f))
    repeat(5) { k ->
        val start=kotlin.time.TimeSource.Monotonic.markNow()
        val post=PostEditingSettings(PostProcessSettings(exposureEv=if(k%2==0) 0f else -.25f))
        val job=engine.prepareRaw(source,2000,1333,film,100,GrainSettings(),post){error("texture")}
        val ms=start.elapsedNow().inWholeMilliseconds
        check(job.width==2000)
        println("prepare $k $ms ms")
    }
}
