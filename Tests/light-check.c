// Closed-loop checks for Light.h. Build: cc -O2 -Wall -Wextra -Werror Tests/light-check.c -lm
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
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
    // Scene recognition on synthetic landscapes (320 x 240, sky line at 40%).
    {
        enum{LW=320,LH=240}; static unsigned char img[LW*LH*4];
        unsigned seed=7;
        #define RND() ((seed=seed*1103515245u+12345u)>>16&255)
        for(int y=0;y<LH;y++)for(int x=0;x<LW;x++){
            unsigned char *p=img+4*(y*LW+x);
            if(y<96){int t=y*40/96; p[0]=(unsigned char)(110+t); p[1]=(unsigned char)(160+t/2); p[2]=230;}
            else{int n=(int)RND()%60; p[0]=(unsigned char)(40+n/2); p[1]=(unsigned char)(90+n); p[2]=(unsigned char)(35+n/3);}
            p[3]=255;
        }
        LMLight s=lmMeasure(img,LW,LH,0,0,0,100,.004f,0,0);
        check(s.horizonConfidence>.5f && fabsf(s.horizon-.4f)<.05f,"sky line found at 40%");
        check(s.snow<.2f && s.mirror<.5f,"no snow, no reflection in a meadow");
        // Still lake: mirror the sky and a ridge into the lower half.
        for(int y=0;y<LH/2;y++)for(int x=0;x<LW;x++){
            unsigned char *p=img+4*(y*LW+x);
            int ridge=60+(int)(25*sinf(x*.05f)+12*sinf(x*.13f));
            if(y<ridge){int t=y*30/LH; p[0]=(unsigned char)(120+t); p[1]=(unsigned char)(165+t); p[2]=235;}
            else{p[0]=70;p[1]=(unsigned char)(85+(x*7%23));p[2]=60;}
            unsigned char *q=img+4*((LH-1-y)*LW+x);
            q[0]=(unsigned char)(p[0]*.8f); q[1]=(unsigned char)(p[1]*.8f); q[2]=(unsigned char)(p[2]*.85f);
        }
        s=lmMeasure(img,LW,LH,0,0,0,100,.004f,0,0);
        check(s.mirror>.5f && fabsf(s.mirrorAxis-.5f)<.06f,"reflection found on its axis");
        // Snowfield under a blue sky.
        for(int y=0;y<LH;y++)for(int x=0;x<LW;x++){
            unsigned char *p=img+4*(y*LW+x);
            if(y<80){p[0]=90;p[1]=140;p[2]=220;} else {int n=(int)RND()%14; p[0]=(unsigned char)(214+n); p[1]=(unsigned char)(222+n); p[2]=(unsigned char)(236+n/2);}
        }
        s=lmMeasure(img,LW,LH,0,0,0,100,.004f,0,0);
        check(s.snow>.5f && s.whiteLift==0,"snow recognised and not stretched");
        // Grey card scene with a green cast: the correction points the other way, a neutral one is left alone.
        for(int i=0;i<LW*LH;i++){int v=60+(i*37%150); img[4*i]=(unsigned char)v; img[4*i+1]=(unsigned char)(v*1.12f>255?255:v*1.12f); img[4*i+2]=(unsigned char)v;}
        s=lmMeasure(img,LW,LH,0,0,0,100,.004f,0,0);
        check(s.wbGreen<-.01f,"green cast is reduced");
        float o[4]; lmColor(.5f,.56f,.5f,s,0,0,o);
        check(o[1]-o[0]<.06f-.005f,"grey moves back toward neutral");
        for(int i=0;i<LW*LH;i++){int v=60+(i*37%150); img[4*i]=img[4*i+1]=img[4*i+2]=(unsigned char)v;}
        s=lmMeasure(img,LW,LH,0,0,0,100,.004f,0,0);
        check(fabsf(s.wbGreen)<1e-6f && fabsf(s.wbWarm)<1e-6f,"neutral scene keeps its white balance");
        // Reference vectors exported by learn_scenery.py.
        unsigned char patch[16*16*4]={0};
        for(int i=0;i<256;i++){
            patch[4*i]=(i%144)+55; patch[4*i+1]=(i%144)+72; patch[4*i+2]=(i%144)+34;
        }
        LMLight ml=lmMeasure(patch,16,16,0,0,0,80,.004f,0,0);
        check(fabsf(ml.learnedEV-(.223277658f*.43f-.022f)*.91f)<.0001f,"exposure parity");
        check(fabsf(ml.learnedWarm+(.191557795f*.34f-.019f)*.86f)<.0001f,"warmth parity");
        check(fabsf(ml.learnedGreen+(.77625477f*.24f-.014f)*.87f)<.0001f,"tint parity");
        check(ml.sceneryConfidence>=.19f && ml.sceneryConfidence<=1,"scene confidence bounds");
        check(ml.detailCentre>0 && ml.detailCentre<1,"layout feature bounds");
        check(!lmMeasure(patch,16,16,0,0,1,80,.004f,0,0).scenery,"skip scenic model on portraits");
        // A zero-initialised meter must not tint anything (Swift builds LMLight() before analysis).
        LMLight z; memset(&z,0,sizeof z);
        for(int i=0;i<=10;i++){float g=i/10.f; lmColor(g,g,g,z,0,0,o); check(fabsf(o[0]-o[1])<1e-4f && fabsf(o[1]-o[2])<1e-4f,"no tint from an empty meter");}
        #undef RND
    }
    printf("Light.h closed-loop checks passed: %d. Dim face %.2f (old loop %.2f), start -0.4 EV -> %+.2f, start +0.5 EV -> %+.2f.\n",
           passed,faceDim,faceOld,a,b);
    return 0;
}
