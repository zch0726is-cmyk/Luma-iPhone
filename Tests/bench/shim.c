// Benchmark shim: exposes the camera's C engine to Python. Build with -DLIGHT='"path/Light.h"'.
#include LIGHT
#include <string.h>
int light_size(void){return (int)sizeof(LMLight);}
void bench_measure(const unsigned char *rgba,int w,int h,LMLight *out){
    *out=lmMeasure(rgba,w,h,0,0,0,100,.004f,0,0);
}
// Build the same 33^3 cube the app gives CIColorCube and apply it with trilinear interpolation.
static float cube[33*33*33*4];
void bench_apply(const unsigned char *in,int n,const LMLight *m,int style,unsigned char *out){
    const int S=33; lmCube(*m,style,0,S,cube);
    for(int i=0;i<n;i++){
        float c[3]; for(int k=0;k<3;k++)c[k]=in[4*i+k]/255.f*(S-1);
        int i0[3],i1[3]; float f[3];
        for(int k=0;k<3;k++){i0[k]=(int)c[k]; if(i0[k]>S-2)i0[k]=S-2; f[k]=c[k]-i0[k]; i1[k]=i0[k]+1;}
        for(int ch=0;ch<3;ch++){
            float v=0;
            for(int dr=0;dr<2;dr++)for(int dg=0;dg<2;dg++)for(int db=0;db<2;db++){
                int r=dr?i1[0]:i0[0],g=dg?i1[1]:i0[1],b=db?i1[2]:i0[2];
                float wgt=(dr?f[0]:1-f[0])*(dg?f[1]:1-f[1])*(db?f[2]:1-f[2]);
                v+=wgt*cube[4*((b*S+g)*S+r)+ch];
            }
            int q=(int)(v*255+.5f); out[4*i+ch]=(unsigned char)(q<0?0:q>255?255:q);
        }
        out[4*i+3]=255;
    }
}
