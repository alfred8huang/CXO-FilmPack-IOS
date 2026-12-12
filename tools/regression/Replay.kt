@file:OptIn(kotlinx.cinterop.ExperimentalForeignApi::class)
import dev.cxo.filmpack.core.*
import dev.cxo.filmpack.engine.*
import kotlinx.cinterop.*
import platform.posix.*

fun rawBytes(path: String): ByteArray {
    val src = openFileSource(path)
    return try { src.read(0, src.size.toInt()) } finally { src.close() }
}

fun ByteArray.floatRgb(): FloatArray = FloatArray(size / 16 * 3) { i ->
    val o = i / 3 * 16 + i % 3 * 4
    Float.fromBits((this[o].toInt() and 255) or ((this[o+1].toInt() and 255) shl 8) or
        ((this[o+2].toInt() and 255) shl 16) or (this[o+3].toInt() shl 24))
}
fun save(path:String,p:COpaquePointer,size:Int){
    val file=requireNotNull(fopen(path,"wb"))
    try { check(fwrite(p,1u,size.convert(),file).toInt()==size) } finally { fclose(file) }
}
fun main(args:Array<String>){
    val root=args[0]
    val engine=FilmEngine(FileAssetProvider("Assets"),"Assets/native-grain8-v1.cxograinpack")
    val portra=engine.films.first{it.id=="ColorModeArgentiqueKodakPortra400"}
    val fuji=engine.films.firstOrNull{it.id.contains("Superia200E6")}
    val bw=engine.films.firstOrNull{it.id.contains("TriX")}
    val source=RawSource("$root/DSC01791-camera.rgb16",2000,1333,"ILCE-7RM5","Sony",14,15871,floatArrayOf(2645f,1024f,1721f,1024f))
    val rgbFilms=engine.films.filter{it.model=="rgb"}
    check(rgbFilms.size==3)
    for (mode in listOf("srgb16","lib","new","srgb")) {
        val linear=mode=="new"
        val sixteen=mode=="srgb16"
        val display=mode.startsWith("srgb")
        val h=if(sixteen)259 else if(linear)1334 else 1333
        val w=2000
        val sample=if(linear)rawBytes("$root/DSC01791-new-256x171.bin").floatRgb() else null
        val raw=if(sixteen) {
            // All cube corners, a neutral ramp and deterministic outlying colors.
            var state=1u
            ByteArray(w*h*8) { i ->
                val pixel=i/8
                val lane=i%8/2
                state=state*1664525u+1013904223u
                when {
                    lane==3 -> (-1).toByte()
                    pixel<8 -> if(pixel and (1 shl lane)!=0) (-1).toByte() else 0
                    pixel<65544 -> ((pixel-8) shr (8*(i%2))).toByte()
                    else -> (state shr 24).toByte()
                }
            }
        } else if(display) {
            val bytes=rawBytes("$root/DSC01791-lib-nofilm.rgb")
            ByteArray(w*h*4){if(it%4==3) (-1).toByte() else bytes[it/4*3+it%4]}
        } else rawBytes(if(linear)"$root/DSC01791-new-2000x1334.bin" else source.path)
        val stride=if(sixteen)8 else if(display)4 else if(linear)16 else 6
        val channels=if(display||linear)4 else 3
        val cases=mutableListOf<Triple<FilmChoice?,Int,Int>>()
        if(!display) for((film,strength) in listOf(null to 100,portra to 100,portra to 62,fuji to 100,bw to 100))
            cases.add(Triple(film,strength,0))
        for(film in rgbFilms) {
            if(sixteen) {
                cases.add(Triple(film,150,200))
                continue
            }
            cases.add(Triple(film,100,0))
            cases.add(Triple(film,62,100))
        }
        cases.add(Triple(portra,100,75))
        cases.add(Triple(requireNotNull(bw),100,135))
        for((film,strength,level) in cases) {
            val noTex:(String)->Texture={error("texture")}
            val grain=GrainSettings(enabled=level>0,identifier=portra.token,intensity=level,seed=17L+level)
            val post=if(sixteen) PostEditingSettings(PostProcessSettings(exposureEv=0.7f,contrast=17,shadows=14)) else PostEditingSettings()
            if(sixteen) check(!canUseMetal(engine.prepare(w,h,requireNotNull(film),0,grain,post,noTex)))
            val job=if(display) engine.prepare(w,h,requireNotNull(film),strength,grain,post,noTex)
                else if(linear) engine.prepareLinearRaw("test",w,h,5330.378f,2.94f,null,2f,sample,film,strength,grain,PostEditingSettings(),noTex)
                else engine.prepareRaw(source,w,h,film,strength,grain,PostEditingSettings(),noTex)
            val prefix="work/test/$mode-${film?.id}-$strength-$level"
            check(canUseMetal(job))
            val params=job.filmParameters() ?: if(rgbMetalSize(job)>0) FloatArray(rgbMetalSize(job)/4).also { a ->
                a.usePinned { copyRgbMetal(job,it.addressOf(0),a.size*4) }
            } else null
            if(film?.model=="rgb") check(params!=null && params[2]==0f)
            if(level>0) {
                val bytes=ByteArray(grainMetalSize(job))
                bytes.usePinned {
                    copyGrainMetal(job,it.addressOf(0),bytes.size)
                    save("$prefix.grain",it.addressOf(0),bytes.size)
                }
            }
            val cpu=ByteArray(w*h*4)
            val pre=ShortArray(w*h*3)
            for(top in 0 until h step 128) {
                val rows=minOf(h-top,128)
                val n=w*rows
                raw.usePinned { src ->
                    if(params!=null) pre.usePinned { dst ->
                        rawTile(job,src.addressOf(top*w*stride),n*stride,channels,linear,top,rows,true,true,dst.addressOf(top*w*3),n*6)
                    }
                    else {
                        val wide=FloatArray(n*3)
                        wide.usePinned { dst ->
                            rawTile(job,src.addressOf(top*w*stride),n*stride,channels,linear,top,rows,true,false,dst.addressOf(0),n*12)
                        }
                        for(i in wide.indices) pre[top*w*3+i]=kotlin.math.round(wide[i]*32767f).toInt().coerceIn(0,32767).toShort()
                    }
                    cpu.usePinned { dst ->
                        rawTile(job,src.addressOf(top*w*stride),n*stride,channels,linear,top,rows,false,false,dst.addressOf(top*w*4),n*4)
                    }
                }
            }
            if(!display && level==0 && strength==100 && (film==null || film==portra)) {
                val tag=if(film==null)"nofilm" else "portra"
                val expected=rawBytes("$root/DSC01791-$mode-$tag.rgb")
                val diff=expected.indices.count { cpu[it/3*4+it%3]!=expected[it] }
                println("$mode $tag: $diff differences vs reference")
                check(diff==0)
            }
            val header=params ?: floatArrayOf(-1f)
            header.usePinned { save("$prefix.params",it.addressOf(0),header.size*4) }
            pre.usePinned { save("$prefix.pre",it.addressOf(0),pre.size*2) }
            cpu.usePinned { save("$prefix.cpu",it.addressOf(0),cpu.size) }
            println("$prefix: ${header.take(4)}")
        }
    }
}
