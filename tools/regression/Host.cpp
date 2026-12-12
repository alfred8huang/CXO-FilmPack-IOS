// Run the same film function used by the Metal kernel with clang extended vectors.
// Compare with the Kotlin output after a scalar integer LCMS evaluation.
#include "../../iOS/CXOFilmPack/Core/FilmRGB.h"
#include <vector>
#include <string>
#include <fstream>
#include <cstdint>
#include <stdexcept>
#include <iostream>
#include <algorithm>
template<class T> std::vector<T> readFile(std::string name, int header=0) {
    std::ifstream in(name,std::ios::binary|std::ios::ate);
    if(!in) throw std::runtime_error(name);
    auto n=long(in.tellg())-header;
    std::vector<T> a(n/sizeof(T));in.seekg(header);
    if(n<=0||n%sizeof(T)||!in.read((char*)a.data(),n)) throw std::runtime_error(name);
    return a;
}
int main(int argc,char**argv) {
    const auto table=readFile<uint16_t>("Assets/films/output-cmm/widegamut-to-srgb.lcmsbin",44);
    int bad=0;
    for(int f=1;f<argc;f++) {
        std::string tag=argv[f]; tag.resize(tag.size()-7);
        auto p=readFile<float>(tag+".params");
        auto raw=readFile<uint16_t>(tag+".pre");
        auto ref=readFile<uint8_t>(tag+".cpu");
        if(raw.size()*4!=ref.size()*3) return 2;
        std::vector<uint8_t> grain;
        unsigned dummy=0;
        const unsigned *g=&dummy;
        if(tag.substr(tag.rfind('-')+1)!="0") {
            grain=readFile<uint8_t>(tag+".grain");
            g=reinterpret_cast<const unsigned *>(grain.data());
            if(grain.size()<1040 || !g[1] || g[1]>g[0] || g[3]!=2000 ||
               1040ull+3ull*g[0]*g[1]>grain.size()) return 4;
        }
        size_t changed=0; int peak=0;
        for(size_t i=0;i<raw.size()/3;i++) {
            float3 x={float(raw[3*i]),float(raw[3*i+1]),float(raw[3*i+2])};
            float3 q=p[0]<0 ? x : p[2]==0 ? rgbFilmQ15(x,p.data()) : filmQ15(x,p.data());
            const unsigned origin=unsigned(i/(128*2000))*(128*2000);
            q=grainQ15(q,g,origin+unsigned(i-origin));
            unsigned stride[3]={3267,99,3},offset=0,frac[3],axes[3]={0,1,2};
            for(int c=0;c<3;c++) {
                if(!(q[c]>=0 && q[c]<=32767)) return 3;
                unsigned code=unsigned(q[c])*2+(unsigned(q[c])>>14);
                unsigned x=32*code; x+=(x+32767)/65535;
                offset+=(x>>16)*stride[c]; frac[c]=x&65535;
                if(code==65535) stride[c]=0;
            }
            std::sort(axes,axes+3,[&](int a,int b){return frac[a]>frac[b];});
            for(int c=0;c<3;c++) {
                unsigned j=offset+c,first=table.at(j),prev=first,r=0x8001;
                for(int a:axes) {
                    unsigned next=table.at(j+=stride[a]);
                    r+=(next-prev)*frac[a];prev=next;
                }
                r+=int32_t(r)>>16;
                unsigned result=(first+(int32_t(r)>>16))&65535;
                int delta=std::abs(int((result+128)/257)-int(ref[4*i+c]));
                if(delta>0)changed++;
                peak=std::max(peak,delta);
            }
        }
        std::cout<<tag<<" changed="<<changed<<"/"<<raw.size()<<" max="<<peak<<std::endl;
        bad+=peak>1;
    }
    return bad!=0;
}
