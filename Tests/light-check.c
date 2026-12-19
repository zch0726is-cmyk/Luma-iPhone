// Closed-loop checks for Light.h. Build: cc -O2 -Wall -Wextra -Werror Tests/light-check.c -lm
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include "../Luma/Light.h"

#define W 144
#define H 192
static unsigned char px[W*H*4];
static int passed=0;
static void check(int ok,const char *label){
    if(!ok){fprintf(stderr,"FAILED: %s\n",label);exit(1);}
    passed++;
}
static float srgb(float v){return v<=.04045f?v/12.92f:powf((v+.055f)/1.055f,2.4f);}
static float enc(float l){l=l<0?0:(l>1?1:l);return l<=.0031308f?12.92f*l:1.055f*powf(l,1/2.4f)-.055f;}

// Render a scene (display values at bias 0) as the camera would show it at `bias`.
static void scene(float face0,float back0,float bias){
    for(int y=0;y<H;y++)for(int x=0;x<W;x++){
        int in=x>=36 && x<108 && y>=48 && y<144;
        float v=enc(srgb(in?face0:back0)*powf(2,bias));
        unsigned char c=(unsigned char)(v*255+.5f);
        unsigned char *p=px+4*(y*W+x);
        p[0]=p[1]=p[2]=c;p[3]=255;
    }
}
// The app's update loop: move toward the target by at most 0.28 EV, ignore changes under 0.10.
static float settle(float face0,float back0,float start,int useBias,float *faceOut){
    LMRegion r={.25f,.25f,.5f,.5f};
    float bias=start;
    for(int i=0;i<40;i++){
        scene(face0,back0,bias);
        LMLight m=lmMeasure(px,W,H,&r,1,1,60,.005f,0,useBias?bias:0);
        float step=m.ev-bias;
        if(fabsf(step)<=.10f)break;
        bias+=step>.28f?.28f:(step<-.28f?-.28f:step);
    }
    scene(face0,back0,bias);
    if(faceOut)*faceOut=px[4*(96*W+72)]/255.f;
    return bias;
}

int main(void){
    for(int i=0;i<=1000;i++){
        float x=.001f+i*.0099f;
        check(fabsf(lmLog2(x)-log2f(x))<2e-5f,"log2");
        float e=-8+i*.016f;
        check(fabsf(lmExp2(e)/exp2f(e)-1)<2e-5f,"exp2");
    }
    for(int i=0;i<=255;i++){
        float v=i/255.f;
        check(fabsf(lmLinear(v)-srgb(v))<2e-5f,"sRGB decode");
        check(fabsf(lmEncode(lmLinear(v))-v)<1e-4f,"sRGB round trip");
    }
    // Dim face in an ordinary room. The target must not depend on where exposure started.
    float faceNew,faceOld;
    float a=settle(.38f,.55f,-.4f,1,&faceNew), b=settle(.38f,.55f,.5f,1,NULL);
    check(fabsf(a-b)<.16f,"closed loop converges to one exposure");
    float old=settle(.38f,.55f,0,0,&faceOld);
    check(old<a,"uncompensated loop undershoots");
    check(faceNew>faceOld+.025f,"dim face gets brighter than with the uncompensated loop");
    check(faceNew>.40f && faceNew<.55f,"dim face ends near the target");
    float faceDim=faceNew;
    // Bright face: pull down, never past the bound.
    float c=settle(.78f,.50f,0,1,&faceNew);
    check(c<-.2f && c>=-.61f && faceNew<.74f,"bright face is pulled down");
    // Face already right: leave it.
    float d=settle(.49f,.45f,0,1,NULL);
    check(fabsf(d)<.12f,"well exposed face is left alone");
    // Window backlight: lift the face but protect the window.
    float e=settle(.27f,.985f,0,1,&faceNew);
    check(e>.05f && e<.71f,"backlit face lifted within bounds");

    // Selection score.
    scene(.45f,.5f,0);
    LMRegion r={.25f,.25f,.5f,.5f};
    LMLight m=lmMeasure(px,W,H,&r,1,1,60,.005f,0,0);
    check(lmScore(m,.6f,.9f,20,0)>lmScore(m,.75f,.12f,20,0),"closed eyes outweigh a small quality edge");
    check(fabsf(lmScore(m,.6f,.8f,20,0)-lmScore(m,.6f,1,20,0))<1e-6f,"open eyes are not penalised");
    check(lmScore(m,.6f,.9f,30,0)>lmScore(m,.6f,.9f,6,0)+.1f,"sharper frame wins");
    check(lmRank(m,.6f,0)==lmScore(m,.6f,-1,-1,0),"legacy rank");
    // Sharpness on a crop: a crisp checker against the same checker blurred.
    static unsigned char crisp[64*64*4],soft[64*64*4];
    for(int y=0;y<64;y++)for(int x=0;x<64;x++){
        int v=((x>>3)^(y>>3))&1?190:70;
        crisp[4*(y*64+x)]=crisp[4*(y*64+x)+1]=crisp[4*(y*64+x)+2]=(unsigned char)v;
    }
    for(int y=0;y<64;y++)for(int x=0;x<64;x++){
        int s=0,k=0;
        for(int dy=-3;dy<=3;dy++)for(int dx=-3;dx<=3;dx++){
            int yy=y+dy,xx=x+dx; if(yy<0||yy>63||xx<0||xx>63)continue;
            s+=crisp[4*(yy*64+xx)];k++;
        }
        soft[4*(y*64+x)]=soft[4*(y*64+x)+1]=soft[4*(y*64+x)+2]=(unsigned char)(s/k);
    }
    float sc=lmSharp(crisp,64,64),ss=lmSharp(soft,64,64);
    check(sc>2*ss && ss>=0,"blur lowers sharpness");
    check(lmSharp(crisp,4,4)<0,"tiny crop rejected");
    printf("Light.h closed-loop checks passed: %d. Dim face %.2f (old loop %.2f), start -0.4 EV -> %+.2f, start +0.5 EV -> %+.2f.\n",
           passed,faceDim,faceOld,a,b);
    return 0;
}
