#include "../Luma/Light.h"
#define MAX_PIXELS (2048*2048)
static unsigned char rgba[MAX_PIXELS*4];
static LMRegion boxes[8];
static LMLight meter;
unsigned char *buffer(void){return rgba;}
void region(int i,float x,float y,float w,float h){if(i>=0 && i<8)boxes[i]=(LMRegion){x,y,w,h};}
float *measure(int w,int h,int n,int faces,float iso,float duration,float motion){
    if(w>0 && h>0 && w<=2048 && h<=2048)
        meter=lmMeasure(rgba,w,h,boxes,n,faces,iso,duration,motion,0);
    return &meter.mean;
}
int flags(void){return 2*meter.dark+meter.backlit;}
float rankPhoto(float fcq,int missing){return lmRank(meter,fcq,missing);}
float difference(int n){return n>0 && n<=MAX_PIXELS/2?lmMotion(rgba,rgba+4*n,n):0;}
void paint(int w,int h,int style,int n){
    if(w<=0 || h<=0 || w>2048 || h>2048)return;
    for(int y=0;y<h;y++)for(int x=0;x<w;x++){
        unsigned char *p=rgba+4*(y*w+x);
        float amount=0;
        for(int i=0;i<n && i<8;i++){
            LMRegion r=boxes[i];
            float dx=x-(r.x+r.w*.5f)*w,dy=y-(r.y+r.h*.5f)*h;
            float unit=lmMax(r.w*w,r.h*h);
            if(unit<2)continue;
            float d=__builtin_sqrtf(dx*dx+dy*dy)/unit;
            amount=lmMax(amount,1-lmLevel(d,.27f,.95f));
        }
        float out[4];
        lmColor(p[0]/255.f,p[1]/255.f,p[2]/255.f,meter,style,amount,out);
        for(int c=0;c<3;c++)p[c]=(unsigned char)(out[c]*255+.5f);
    }
}
void cube(int style,int size){if(size>=2 && size<=33)lmCube(meter,style,0,size,(float *)(void *)rgba);}
