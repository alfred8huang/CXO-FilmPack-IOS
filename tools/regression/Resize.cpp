#include "cxo_raw.h"
#include <chrono>
#include <cstdio>
#include <vector>
#include <algorithm>
#include <stdexcept>
extern "C" int baseline(const char*,int,int,int,uint16_t*,int*,int*);
int main(int argc,char**argv) {
    if(argc!=2)return 2;
    for(int edge:{180,360,2000,16,1025,3840}){
        int w,h;
        if(cxo_raw_load_scaled(argv[1],9504,6336,edge,nullptr,&w,&h))return 2;
        std::vector<uint16_t>a((size_t)w*h*4),b(a.size());
        std::vector<double> timing[2];
        int runs=edge==180||edge==360||edge==2000?8:1;
        for(int k=0;k<runs;k++){
            for(int j=0;j<2;j++){
                int f=(j+k)%2;
                auto start=std::chrono::steady_clock::now();
                if((f?cxo_raw_load_scaled:baseline)(argv[1],9504,6336,edge,f?b.data():a.data(),&w,&h))return 3;
                if(k)timing[f].push_back(std::chrono::duration<double,std::milli>(std::chrono::steady_clock::now()-start).count());
            }
            if(a!=b)throw std::runtime_error("resize changed");
        }
        printf("edge %d matches",edge);
        if(runs>1){
            for(auto& t:timing){std::sort(t.begin(),t.end()); printf(" %.2f ms",t[3]);}
        }
        puts("");
    }
}
