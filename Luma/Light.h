#ifndef LUMA_LIGHT_H
#define LUMA_LIGHT_H
#include "ScenicWeights.h"
static inline float lmLayoutTarget(int type){return type>=1 && type<=5?viewCentres[type-1]:.5f;}
// Shared portable engine. The input is upright, top row first, display-referred sRGB RGBA.
typedef struct { float x, y, w, h; } LMRegion;
typedef struct {
    float mean, low, mid, high, white, nearWhite, clipped, warmth, subject, detail;
    float ev, shadows, shoulder, fill, strength, motion;
    float learnedEV, learnedWarm, learnedGreen;
    float sceneryConfidence, detailCentre, detailTarget;
    int scenery; // 1 sunset, 2 snow, 3 greenery, 4 water, 5 terrain; 0 unknown
    int count, backlit, dark;
    // AI colour, measured per picture. All zero means "leave it alone".
    float wbWarm, wbGreen;      // log2 corrections applied in linear light (R/B axis, G axis)
    float black, whiteLift;     // display black point to remove, highlight stretch (1 - white point)
    float contrast, vibrance;   // S-curve amount, low-chroma saturation boost
    // Scene recognition from the pixels.
    float sky, horizon, tilt, horizonConfidence; // sky share, horizon height (0 top..1), radians
    float golden, snow, haze, foliage, mirror, skyDetail, mirrorAxis; // skyDetail = sky/ground interest
} LMLight;

static inline float lmMin(float a,float b){return a<b?a:b;}
static inline float lmMax(float a,float b){return a>b?a:b;}
static inline float lmAbs(float a){return a<0?-a:a;}
static inline float lmUnit(float a){return lmMax(0,lmMin(1,a));}
static inline float lmLevel(float a,float lo,float hi){return lmUnit((a-lo)/(hi-lo));}
static inline int lmY(const unsigned char *p){return (54*p[0]+183*p[1]+19*p[2]+128)>>8;}
static inline float lmQ(const int *hist,int total,int percent) {
    int j=0, n=(total*percent+99)/100;
    for(int i=0;i<256;i++){ j+=hist[i]; if(j>=n)return i/255.f; }
    return 1.f;
}
// Freestanding log2/exp2 (the engine also builds for wasm without libc). Error < 1e-5.
static inline float lmLog2(float x){
    if(!(x>1e-30f))return -100.f;
    union{float f;unsigned int i;}u; u.f=x;
    int e=(int)((u.i>>23)&255u)-127;
    u.i=(u.i&0x007FFFFFu)|0x3F800000u;
    float t=(u.f-1)/(u.f+1),t2=t*t;
    float ln=2*t*(1+t2*(1.f/3+t2*(1.f/5+t2*(1.f/7+t2*(1.f/9)))));
    return (float)e+ln*1.44269504f;
}
static inline float lmExp2(float x){
    if(x<-126)return 0;
    if(x>127)x=127;
    int n=(int)x; if((float)n>x)n--;
    float f=(x-(float)n)*.69314718f;
    float s=1+f*(1+f*(.5f+f*(1.f/6+f*(1.f/24+f*(1.f/120+f*(1.f/720+f*(1.f/5040)))))));
    union{float f;unsigned int i;}u; u.i=(unsigned int)(n+127)<<23;
    return s*u.f;
}
static inline float lmLinear(float v){v=lmUnit(v);return v<=.04045f?v/12.92f:lmExp2(2.4f*lmLog2((v+.055f)/1.055f));}
static inline float lmEncode(float l){
    if(l<=0)return 0;
    if(l>=1)return 1;
    return l<=.0031308f?12.92f*l:1.055f*lmExp2(lmLog2(l)/2.4f)-.055f;
}
// Display value after changing exposure by `stops` (sRGB model of the preview).
static inline float lmShift(float v,float stops){return lmEncode(lmLinear(v)*lmExp2(stops));}

// AI colour constants, chosen by Tests/bench: coordinate search on half of 154 reference photos
// (landscapes, Kodak suite) with synthetic capture errors, checked on the other half.
// The search kept everything conservative: iPhone captures are usually right already.
#ifndef LM_BLACK_T
#define LM_BLACK_T 0.16f
#endif
#ifndef LM_BLACK_K
#define LM_BLACK_K 0.3f
#endif
#ifndef LM_WHITE_T
#define LM_WHITE_T 0.7f
#endif
#ifndef LM_WHITE_K
#define LM_WHITE_K 0.9f
#endif
#ifndef LM_CON_T
#define LM_CON_T 0.4f
#endif
#ifndef LM_CON_K
#define LM_CON_K 0.4f
#endif
#ifndef LM_VIB_T
#define LM_VIB_T 0.08f
#endif
#ifndef LM_VIB_K
#define LM_VIB_K 1.0f
#endif
#ifndef LM_WB_WARM_DEAD
#define LM_WB_WARM_DEAD 0.12f
#endif
#ifndef LM_WB_COOL_DEAD
#define LM_WB_COOL_DEAD 0.12f
#endif
#ifndef LM_WB_WARM_K
#define LM_WB_WARM_K 0.0f
#endif
#ifndef LM_WB_COOL_K
#define LM_WB_COOL_K 0.3f
#endif
#ifndef LM_WB_TINT_DEAD
#define LM_WB_TINT_DEAD 0.05f
#endif
#ifndef LM_WB_TINT_K
#define LM_WB_TINT_K 0.5f
#endif

static inline float lmSqrt(float x){return x>0?lmExp2(.5f*lmLog2(x)):0;}

// Scene recognition and AI colour. Runs on the same small buffer as the meter.
// Colour policy (tuned on 154 reference photos with synthetic capture errors, Tests/bench):
//   white balance is estimated on near-neutral pixels; green/magenta casts are removed firmly,
//   cool casts partly, warm casts barely (golden hour, tungsten mood stay); no fixed tints;
//   levels and contrast follow the histogram; saturation is a vibrance on dull pictures only.
static inline void lmScene(const unsigned char *pixels,int w,int h,LMLight *mp,const int *hist,float noise){
    LMLight m=*mp;
    int n=w*h;
    float lin[256];
    for(int i=0;i<256;i++)lin[i]=lmLinear(i/255.f);
    double nr=0,ng=0,nb=0,nw=0, chroma=0; int snow=0, leaf=0, grey=0;
    int top[256]={0};
    for(int i=0;i<n;i++){
        const unsigned char *p=pixels+4*i;
        int r=p[0],g=p[1],b=p[2],y=lmY(p);
        int mx=r>g?(r>b?r:b):(g>b?g:b), mn=r<g?(r<b?r:b):(g<b?g:b);
        float c=mx>0?(float)(mx-mn)/mx:0;
        chroma+=(mx-mn)/255.0;
        if(y>=56 && y<=246 && mx<250 && c<.24f){
            float wt=(float)y*(1-c/.24f);
            nr+=wt*lin[r]; ng+=wt*lin[g]; nb+=wt*lin[b]; nw+=wt; grey++;
        }
        top[y]++;
        if(y>160 && c<.22f && b+10>=r && i>n*3/10)snow++;
        if(g>r+8 && g>=b && c>.18f && y>25)leaf++;
    }
    float sat=(float)(chroma/n);
    // Warmth of the brightest 5% (highlights take the colour of the light, not of the objects).
    int cut=255,acc=0; while(cut>0 && acc+top[cut]<n/20){acc+=top[cut];cut--;}
    double hw=0; int hn=0;
    for(int i=0;i<n;i++){const unsigned char *p=pixels+4*i; if(lmY(p)>=cut){hw+=((int)p[0]-p[2])/255.0;hn++;}}
    float hiWarm=hn?(float)(hw/hn):0;
    m.snow=lmLevel((float)snow/n,.06f,.22f);
    m.foliage=lmLevel((float)leaf/n,.08f,.35f);
    float p1=lmQ(hist,n,1), p5=lmQ(hist,n,5), p95=lmQ(hist,n,95), p995=lmQ(hist,n,99);
    float spread=p95-p5;
    (void)p1;

    // White balance from the weighted neutral estimate.
    float conf=lmLevel((float)grey/n,.015f,.12f);
    if(nw>0 && conf>0){
        float R=(float)(nr/nw),G=(float)(ng/nw),B=(float)(nb/nw);
        float u=lmLog2(lmMax(1e-4f,R)/lmMax(1e-4f,B));
        float v=lmLog2(lmMax(1e-4f,G))-.5f*(lmLog2(lmMax(1e-4f,R))+lmLog2(lmMax(1e-4f,B)));
        // Warm casts are often the light itself; keep them, more so at golden hour and at night.
        // Golden hour / warm light: neutrals are warm and so are the highlights.
        m.golden=lmLevel(u,.10f,.30f)*lmLevel(hiWarm,.04f,.16f);
        float warmKeep=m.dark?.08f:LM_WB_WARM_K*(1-m.golden);
        // Dead bands: Apple's white balance is usually right; only clear casts get touched.
        float uu=u>0?lmMax(0,u-LM_WB_WARM_DEAD):lmMin(0,u+LM_WB_COOL_DEAD);
        float vv=v>0?lmMax(0,v-LM_WB_TINT_DEAD):lmMin(0,v+LM_WB_TINT_DEAD);
        float du=uu>0?-uu*warmKeep:-uu*LM_WB_COOL_K;
        float dv=-vv*LM_WB_TINT_K;
        m.wbWarm=lmMax(-.30f,lmMin(.30f,du*conf));
        m.wbGreen=lmMax(-.25f,lmMin(.25f,dv*conf));
    }
    // Levels: take most of a lifted black away, stretch dim highlights part of the way.
    if(!m.dark){
        m.black=p1>LM_BLACK_T?lmMin(.12f,(p1-LM_BLACK_T)*LM_BLACK_K):0;
        m.whiteLift=p995<LM_WHITE_T?lmMin(.18f,(LM_WHITE_T-p995)*LM_WHITE_K):0;
        m.contrast=spread<LM_CON_T?lmMin(.14f,(LM_CON_T-spread)*LM_CON_K):0;
    }else{
        m.contrast=.03f;
    }
    m.vibrance=lmMax(0,lmMin(.15f,(LM_VIB_T-sat)*LM_VIB_K))*(1-.7f*noise)*(m.dark?.4f:1);

    // Sky / ground split. Work on a coarse grid of cell means and, for every candidate line
    // (row x small tilt), score how different the two sides are (Fisher ratio on brightness and
    // two colour-opponent channels) while the upper side looks like sky (bright or blue, smooth).
    // Unlike a pixel-wise sky test this separates sky from smooth blue water at sea horizons.
    enum { GW=64, GH=96 };
    static float cell[3][GH][GW];
    int gw=w<GW?w:GW, gh=h*gw/w; if(gh>GH)gh=GH; if(gh<8)gh=8;
    for(int cy=0;cy<gh;cy++)for(int cx=0;cx<gw;cx++){
        int x0=cx*w/gw,x1=(cx+1)*w/gw,y0=cy*h/gh,y1=(cy+1)*h/gh; double Y=0,A=0,B=0; int c=0;
        for(int y=y0;y<y1;y++)for(int x=x0;x<x1;x++){
            const unsigned char *p=pixels+4*(y*w+x);
            Y+=lmY(p); A+=(int)p[2]-p[0]; B+=(int)p[1]-((int)p[0]+p[2])/2; c++;
        }
        if(!c)c=1;
        cell[0][cy][cx]=(float)(Y/c/255); cell[1][cy][cx]=(float)(A/c/255); cell[2][cy][cx]=(float)(B/c/255);
    }
    // Column prefix sums of each feature and its square.
    static double pre[6][GH+1][GW];
    for(int cx=0;cx<gw;cx++){
        for(int f=0;f<6;f++)pre[f][0][cx]=0;
        for(int cy=0;cy<gh;cy++)for(int f=0;f<3;f++){
            float v=cell[f][cy][cx];
            pre[f][cy+1][cx]=pre[f][cy][cx]+v; pre[f+3][cy+1][cx]=pre[f+3][cy][cx]+(double)v*v;
        }
    }
    float best=0,bestRow=-1,bestTilt=0;
    for(int t=-5;t<=5;t++){
        float slope=t*.0175f; // tan(t) in rows per column: the grid keeps the image proportions
        for(int r=2;r<gh-2;r++){
            double sa[6]={0},sb[6]={0}; int na=0,nb=0;
            for(int cx=0;cx<gw;cx++){
                int row=(int)(r+slope*(cx-gw/2)+.5f); if(row<1)row=1; if(row>gh-1)row=gh-1;
                for(int f=0;f<6;f++){sa[f]+=pre[f][row][cx]; sb[f]+=pre[f][gh][cx]-pre[f][row][cx];}
                na+=row; nb+=gh-row;
            }
            if(na<gw*2 || nb<gw*2)continue;
            double J=0; double ma[3],mb[3],va[3];
            const float floor_[3]={.0016f,.0009f,.0009f};
            for(int f=0;f<3;f++){
                ma[f]=sa[f]/na; mb[f]=sb[f]/nb;
                va[f]=sa[f+3]/na-ma[f]*ma[f]; double vb=sb[f+3]/nb-mb[f]*mb[f];
                double d=ma[f]-mb[f]; J+=d*d/(va[f]+vb+floor_[f]);
            }
            // Upper side must look like sky: bright or blue, and smoother than the ground.
            float skyish=lmLevel((float)ma[0],.35f,.6f)+lmLevel((float)ma[1],0,.06f);
            skyish=lmUnit(skyish)*lmLevel(.03f-(float)va[0],0,.02f);
            if(ma[0]<mb[0]-.08f && ma[1]<=mb[1])skyish*=.3f;
            float score=(float)J*skyish;
            if(score>best){best=score;bestRow=(float)r;bestTilt=t*.0175f;}
        }
    }
    m.sky=0; m.horizon=-1; m.horizonConfidence=0; m.tilt=0; m.skyDetail=0; m.mirror=0;
    if(bestRow>0){
        m.horizon=bestRow/gh; m.tilt=bestTilt; m.sky=m.horizon;
        m.horizonConfidence=lmLevel(best,1.5f,6);
        // Sky versus ground interest (texture plus colourfulness on the grid). Photographers in the
        // reference set gave the ground the larger share unless the sky was clearly the richer part.
        int line=(int)bestRow;
        double st=0,gt=0; int sn=0,gn=0; double sa[2][4]={{0}};
        for(int cy=1;cy<gh-1;cy++)for(int cx=1;cx<gw-1;cx++){
            double t1=lmAbs(cell[0][cy][cx+1]-cell[0][cy][cx-1])+lmAbs(cell[0][cy+1][cx]-cell[0][cy-1][cx]);
            int up=cy<line; double a1=cell[1][cy][cx], b1=cell[2][cy][cx];
            if(up){st+=t1;sn++;}else{gt+=t1;gn++;}
            sa[up][0]+=a1; sa[up][1]+=a1*a1; sa[up][2]+=b1; sa[up][3]+=b1*b1;
        }
        float interest[2];
        for(int k=0;k<2;k++){
            int cnt=k?sn:gn; if(cnt<1)cnt=1;
            double ma=sa[k][0]/cnt, mb=sa[k][2]/cnt;
            float colour=lmSqrt((float)(sa[k][1]/cnt-ma*ma+sa[k][3]/cnt-mb*mb))+.3f*lmSqrt((float)(ma*ma+mb*mb));
            interest[k]=(float)((k?st:gt)/cnt)+.5f*colour;
        }
        m.skyDetail=sn>gw && gn>gw?interest[1]/lmMax(.002f,interest[0]):0; // >1.2: the sky deserves more room
    }
    // Snow: bright, nearly neutral or bluish ground below the sky line (clouds are excluded).
    {
        int from=m.horizonConfidence>.4f?(int)(m.horizon*gh)+1:gh/4, hit=0, tot=0;
        for(int cy=from;cy<gh;cy++)for(int cx=0;cx<gw;cx++){
            float Y=cell[0][cy][cx], A=cell[1][cy][cx], B=cell[2][cy][cx];
            hit+=Y>.62f && A>-.03f && A<.14f && lmAbs(B)<.05f; tot++;
        }
        m.snow=tot?lmLevel((float)hit/tot,.12f,.40f):0;
        if(m.snow>.5f)m.whiteLift=0;
    }
    // Haze is left to Vision's scene labels (fog, haze, mist): on the reference set a dark-channel
    // estimate confused sails, beaches and snow with mist (precision 1/11), so it is not used.
    m.haze=0;
    // Reflection: the row that the picture mirrors best around (shorelines of still water).
    {
        float top=0; int axis=-1;
        for(int a=gh*3/10;a<=gh*7/10;a++){
            int band=a<gh-a?a:gh-a; if(band>gh*3/10)band=gh*3/10;
            // Mirrored pairs (a-d, a+d) against translated pairs (a-d, a+band-d): uniform textures
            // such as forests or falling water correlate both ways; a reflection only mirrored.
            double s[2][5]={{0}}; int c=0;
            for(int d=1;d<band;d++)for(int cx=1;cx<gw-1;cx++){
                // Horizontal edges (outlines of hills, trees, buildings) reappear mirrored in water.
                float u=cell[0][a-d][cx+1]-cell[0][a-d][cx-1];
                float v=cell[0][a+d-1][cx+1]-cell[0][a+d-1][cx-1];
                float t2=cell[0][a+band-d][cx+1]-cell[0][a+band-d][cx-1];
                s[0][0]+=u;s[0][1]+=v;s[0][2]+=u*u;s[0][3]+=v*v;s[0][4]+=u*v;
                s[1][0]+=u;s[1][1]+=t2;s[1][2]+=u*u;s[1][3]+=t2*t2;s[1][4]+=u*t2;c++;
            }
            if(c<gw*3)continue;
            float corr[2];
            for(int k=0;k<2;k++){
                double cov=s[k][4]/c-(s[k][0]/c)*(s[k][1]/c), vu=s[k][2]/c-(s[k][0]/c)*(s[k][0]/c), vv=s[k][3]/c-(s[k][1]/c)*(s[k][1]/c);
                corr[k]=vu>1e-4 && vv>1e-4?(float)(cov/lmSqrt((float)(vu*vv))):0;
            }
            float score=corr[0]-lmMax(0,corr[1]);
            if(corr[0]>.45f && score>top){top=score;axis=a;}
        }
        if(axis>0){m.mirror=lmLevel(top,.25f,.50f); if(m.mirror>.5f && m.horizonConfidence<.5f){m.horizon=(float)axis/gh;}}
        m.mirrorAxis=axis>0?(float)axis/gh:-1;
    }
    *mp=m;
}

// `bias` is the exposure offset (EV) the frame was taken with, relative to the device's own
// auto exposure. Exposure decisions are made on statistics shifted back to bias 0, so the
// returned ev is an absolute target that does not drift as the camera applies it.
// Tone fields (shadows, fill, strength...) describe the pixels as they are. Stills pass 0.
static inline void lmDense(const float *x,int n,const float *w,const float *b,float *z,int k,int hidden){
    for(int j=0;j<k;j++){
        float a=b[j];
        for(int i=0;i<n;i++)a+=x[i]*w[i*k+j];
        z[j]=hidden && a<0?.08f*a:a;
    }
}
static inline float lmResidual(float x,float scale,float noise,float gain,float limit){
    float a=lmMin(limit,lmMax(0,lmMin(1,lmAbs(x))*scale-noise)*gain);
    return x<0?-a:a;
}
// Match the centred samples, band statistics and fifth-brightest channel in learn_scenery.py.
static inline void lmLearn(const unsigned char *pixels,int w,int h,int faces,LMLight *m){
    float x[51]={0},a[51],h1[48],h2[24],z[5],tops[3][5]={{0}};
    float total=0, moment=0;
    x[38]=x[39]=x[40]=1;
    for(int iy=0;iy<16;iy++){
        float last=0;
        for(int ix=0;ix<16;ix++){
            const unsigned char *p=pixels+4*((2*iy+1)*h/32*w+(2*ix+1)*w/32);
            float r=p[0]/255.f,g=p[1]/255.f,b=p[2]/255.f;
            float y=.2126f*r+.7152f*g+.0722f*b,s=lmMax(r,lmMax(g,b))-lmMin(r,lmMin(g,b));
            float d=ix?lmAbs(y-last):0; last=y;
            if(ix){moment+=(d+.005f)*(iy+.5f)/16;total+=d+.005f;}
            float t[]={r,g,b,y*y,s,d,(g-r)*(g-b),(b-r)*y};
            for(int j=0;j<8;j++)x[4*j+iy/4]+=t[j]/64;
            for(int j=0;j<3;j++){
                float val=t[j];x[38+j]=lmMin(x[38+j],val);
                x[41+j]+=(val>.98f)/256.f;x[44+j]+=val/256;x[47+j]+=val*val/256;
                for(int k=0;k<5;k++)if(val>tops[j][k]){
                    float swap=tops[j][k];tops[j][k]=val;val=swap;
                }
            }
        }
    }
    for(int j=0;j<3;j++){x[32+j]=tops[j][0];x[35+j]=tops[j][4];}
    m->detailCentre=moment/total;m->detailTarget=.5f;
    if(!faces){
        for(int i=0;i<50;i++)a[i]=lmMin(5,lmMax(-5,(x[i]-viewMean[i])/viewStd[i]));
        lmDense(a,50,viewW1,viewB1,h1,32,1);
        lmDense(h1,32,viewW2,viewB2,h2,16,1);
        lmDense(h2,16,viewW3,viewB3,z,5,0);
        int best=0;float sum=0;
        for(int i=1;i<5;i++)if(z[i]>z[best])best=i;
        for(int i=0;i<5;i++)sum+=lmExp2(1.442695f*(z[i]-z[best]));
        m->sceneryConfidence=1/sum;
        if(m->sceneryConfidence>.65f){m->scenery=best+1;m->detailTarget=viewCentres[best];}
    }
    x[50]=faces?1:0;
    for(int i=0;i<51;i++)a[i]=lmMin(5,lmMax(-5,(x[i]-naturalMean[i])/naturalStd[i]));
    lmDense(a,51,naturalW1,naturalB1,h1,48,1);
    lmDense(h1,48,naturalW2,naturalB2,h2,24,1);
    lmDense(h2,24,naturalW3,naturalB3,z,3,0);
    m->learnedEV=lmResidual(z[0],.43f,.022f,.91f,.24f);
    m->learnedWarm=lmResidual(z[1],.34f,.019f,.86f,.19f);
    m->learnedGreen=lmResidual(z[2],.24f,.014f,.87f,.15f);
}
static inline LMLight lmMeasure(const unsigned char *pixels, int w,int h,
                                const LMRegion *boxes,int count,int faces,
                                float iso,float seconds,float motion,float bias) {
    LMLight m={0};
    if(!pixels || w<4 || h<4 || w>8192 || h>8192)return m;
    if(!(bias>-3 && bias<3))bias=0;
    int map[256];
    for(int i=0;i<256;i++){
        map[i]=bias==0?i:(int)(lmShift(i/255.f,-bias)*255+.5f);
        if(bias>0 && i>=251)map[i]=255; // already clipped: unknown how far, keep it clipped
    }
    int hist[256]={0},n=w*h, whites=0,hot=0, whites0=0,hot0=0;
    double sum=0, sum0=0, warm=0;
    for(int i=0;i<n;i++){
        const unsigned char *p=pixels+4*i;
        int y=lmY(p), y0=map[y];
        int channel=(p[0]>=254 || p[1]>=254 || p[2]>=254);
        hist[y]++; sum+=y; sum0+=y0; warm+=(int)p[0]-p[2];
        whites+=y>=234; whites0+=y0>=234;
        hot+=(y>=251 || (channel && y>190));
        hot0+=(y0>=251 || (channel && y0>190) || (bias>0 && y>=251));
    }
    m.mean=(float)(sum/n/255.0); m.warmth=(float)(warm/n/255.0);
    m.low=lmQ(hist,n,10); m.mid=lmQ(hist,n,50);
    m.high=lmQ(hist,n,90); m.white=lmQ(hist,n,99);
    m.nearWhite=(float)whites/n; m.clipped=(float)hot/n;
    float all=0, dimmest=1, details=0;
    int regions=0;
    // Each face has equal weight. Trim background and extreme tails inside each region.
    for(int k=0;k<(count>0?count:1) && k<8;k++){
        LMRegion r={.19f,.17f,.62f,.66f};
        if(count>0 && boxes)r=boxes[k];
        float pad=faces?.16f:.07f;
        int x0=(int)lmMax(1,lmUnit(r.x+r.w*pad)*w), x1=(int)lmMin(w-1,lmUnit(r.x+r.w*(1-pad))*w);
        int y0=(int)lmMax(1,lmUnit(r.y+r.h*pad)*h), y1=(int)lmMin(h-1,lmUnit(r.y+r.h*(1-pad))*h);
        int len=(x1-x0)*(y1-y0);
        if(x1<=x0 || y1<=y0 || len<16)continue;
        int local[256]={0};
        double edges=0;
        for(int y=y0;y<y1;y++)for(int x=x0;x<x1;x++){
            const unsigned char *p=pixels+4*(y*w+x);
            int v=lmY(p);
            local[v]++;
            int dx=lmY(p-4)-lmY(p+4),dy=lmY(p-4*w)-lmY(p+4*w);
            float g=lmAbs((float)dx)+lmAbs((float)dy);
            edges+=lmMin(120,lmMax(0,g-6));
        }
        float signal=(lmQ(local,len,25)+2*lmQ(local,len,50)+lmQ(local,len,75))*.25f;
        all+=signal;dimmest=lmMin(dimmest,signal);
        details+=(float)(edges/len); regions++;
    }
    m.count=count>0?regions:0;
    m.subject=regions?.76f*(all/regions)+.24f*dimmest:m.mid;
    m.detail=regions?details/regions:0;
    m.motion=lmUnit(motion);
    float noise=lmLevel(iso,450,2400);
    float lights=lmMax(lmLevel(m.clipped,.003f,.10f),.6f*lmLevel(m.nearWhite,.05f,.33f));
    // The same scene as the device would expose it at bias 0.
    float mean0=(float)(sum0/n/255.0), mid0=map[(int)(m.mid*255+.5f)]/255.f;
    float high0=map[(int)(m.high*255+.5f)]/255.f;
    float subject0=bias==0?m.subject:lmShift(m.subject,-bias);
    float lights0=lmMax(lmLevel((float)hot0/n,.003f,.10f),.6f*lmLevel((float)whites0/n,.05f,.33f));
    m.dark=(mid0<.21f && mean0<.32f) || (iso>=700 && seconds>=.022f && m.mean<.49f);
    m.backlit=m.count && subject0<.47f && high0-subject0>.34f && high0>.71f;
    // Absolute, bounded bias targets. Preserve intentional darkness and near-white paper.
    float bias0=0;
    if(m.count && faces){
        // Stops needed to bring the faces to the target, in linear light. 0.8 hedges against
        // the camera's own tone curve, which already lifts dark faces somewhat.
        float target=m.backlit?.47f:.49f;
        bias0=.8f*lmLog2(lmLinear(target)/lmMax(.002f,lmLinear(subject0)));
        bias0=lmMin(.70f,lmMax(-.60f,bias0));
        bias0-=lights0*(m.backlit?.32f:.42f);
        if(subject0<.35f && m.backlit)bias0=lmMax(.10f,bias0);
    }else{
        if(m.count && m.backlit)bias0=.18f;
        else if(mid0<.34f && !m.dark)bias0=.13f;
        bias0-=lights0*(mid0>.80f?.28f:.58f);
    }
    if(m.dark)bias0=lmMin(bias0,.12f)-.08f*noise;
    if(m.motion>.55f && seconds>.012f)bias0=lmMin(bias0,.06f);
    m.ev=lmMin(.70f,lmMax(-.60f,bias0));
    float range=lmLevel(m.high-m.low,.42f,.9f);
    m.shadows=lmMin(.14f,(.035f*range+.06f*lmLevel(.43f-m.mid,0,.27f))*(1-.65f*noise));
    if(m.dark)m.shadows*=.55f;
    m.shoulder=lmMin(.16f,.075f*lmLevel(m.white,.88f,1)+.085f*lights);
    m.fill=m.count && faces?lmMin(.225f,lmMax(0,(.48f-m.subject)*.75f))*(1-.38f*noise):0;
    m.strength=lmMax(.22f,.83f-.27f*lights-.23f*noise-(faces?.13f:0)-.18f*lmLevel(lmAbs(m.warmth),.10f,.25f));
    lmScene(pixels,w,h,&m,hist,noise);
    lmLearn(pixels,w,h,faces,&m);
    return m;
}

// Edge crispness of a subject crop: the strongest tenth of Laplacian responses (eyes, lashes,
// hair, text) minus the flat-area noise floor. Motion blur and missed focus drop it sharply.
// Only meaningful between frames of the same scene. Returns -1 when the crop is too small.
static inline float lmSharp(const unsigned char *p,int w,int h){
    if(!p || w<8 || h<8 || w>4096 || h>4096)return -1;
    int hist[256]={0},n=0;
    for(int y=1;y<h-1;y++)for(int x=1;x<w-1;x++){
        const unsigned char *c=p+4*(y*w+x);
        int lap=4*lmY(c)-lmY(c-4)-lmY(c+4)-lmY(c-4*w)-lmY(c+4*w);
        if(lap<0)lap=-lap;
        hist[lap>255?255:lap]++; n++;
    }
    if(n<16)return -1;
    int median=-1,seen=0,start=n-n/10;
    double top=0; int tops=0;
    for(int i=0;i<256;i++){
        for(int k=0;k<hist[i];k++){
            if(median<0 && seen>=n/2)median=i;
            if(seen>=start){top+=i;tops++;}
            seen++;
        }
    }
    if(median<0)median=0;
    float edge=tops?(float)(top/tops):0;
    return lmMax(0,edge-1.5f*median);
}

// Compare detail after a noise floor. Only use the Vision face metric on matched subjects.
// eyes: lowest eye openness among faces (0 closed..1 open), -1 unknown.
// sharp: lmSharp of the subject at full resolution, -1 unknown.
static inline float lmScore(LMLight m,float faceQuality,float eyes,float sharp,int missing) {
    float detail=m.detail/(m.detail+16);
    if(sharp>=0)detail=.35f*detail+.65f*(sharp/(sharp+12));
    float share=sharp>=0?.5f:.35f; // a measured full-resolution sharpness earns more weight
    float score=faceQuality>=0?(1-share)*lmUnit(faceQuality)+share*detail:detail;
    if(eyes>=0)score-=.42f*lmLevel(.55f-eyes,0,.40f);
    return score-.21f*lmUnit(m.clipped*5)-.25f*lmLevel(lmAbs(m.subject-.48f),.21f,.47f)
           -.45f*lmMin(2,(float)missing);
}
static inline float lmRank(LMLight m,float faceQuality,int missing) {
    return lmScore(m,faceQuality,-1,-1,missing);
}
static inline float lmMotion(const unsigned char *a,const unsigned char *b,int n){
    if(!a||!b||n<=0)return 0;
    double offset=0,delta=0;
    for(int i=0;i<n;i++)offset+=lmY(a+4*i)-lmY(b+4*i);
    offset/=n;
    for(int i=0;i<n;i++)delta+=lmAbs((float)(lmY(a+4*i)-lmY(b+4*i)-offset));
    return lmLevel((float)(delta/n),4,29);
}

// Neutral endpoints, highlight roll-off, bounded chroma. Input/output use display sRGB.
static inline void lmColor(float r,float g,float b,LMLight m,int style,float local,float *out){
    if(style==0){
        // Preserve deliberately coloured light, low-key scenes and specular highlights.
        float protect=1-.88f*lmMax(m.golden,m.snow);
        float e=m.learnedEV*protect*(m.dark?.25f:.94f);
        float u=m.learnedWarm*protect,v=m.learnedGreen*(1-.55f*m.golden);
        if(e>0)e*=1-lmLevel(m.nearWhite,.04f,.23f);
        r=lmUnit(r+r*(lmExp2(e+u*.5f-v/3)-1)*(1-lmLevel(r,.69f,1)));
        g=lmUnit(g+g*(lmExp2(e+2*v/3)-1)*(1-lmLevel(g,.69f,1)));
        b=lmUnit(b+b*(lmExp2(e-u*.5f-v/3)-1)*(1-lmLevel(b,.69f,1)));
        // Never stack a full grey-world estimate on a learned correction.
        m.wbWarm*=protect*(.39f-.32f*lmLevel(lmAbs(u),0,.055f));
        m.wbGreen*=.55f-.44f*lmLevel(lmAbs(v),0,.04f);
        m.whiteLift*=.48f;m.black*=.43f;m.contrast*=.72f;m.vibrance*=.60f;
        m.shadows*=.56f;m.shoulder*=.66f;
        // AI colour: white balance in linear light, keeping luminance.
        if(m.wbWarm!=0 || m.wbGreen!=0){
            float gr=lmExp2(.5f*m.wbWarm-m.wbGreen/3), gg=lmExp2(2*m.wbGreen/3), gb=lmExp2(-.5f*m.wbWarm-m.wbGreen/3);
            float norm=.2126f*gr+.7152f*gg+.0722f*gb;
            r=lmEncode(lmLinear(r)*gr/norm); g=lmEncode(lmLinear(g)*gg/norm); b=lmEncode(lmLinear(b)*gb/norm);
        }
        // Levels as smooth curves that keep black, white and every step in between distinct:
        // a toe v^2/(v+lo) pulls lifted blacks down, 1-(1-v)^(1/hi) stretches dim highlights.
        float lo=m.black, hi=1-m.whiteLift;
        if(lo>0){
            float k=1+lo;
            r=lmUnit(r*r/(r+lo)*k); g=lmUnit(g*g/(g+lo)*k); b=lmUnit(b*b/(b+lo)*k);
        }
        if(hi<1){
            float e=1/lmMax(.6f,hi);
            r=1-lmExp2(e*lmLog2(lmMax(1e-6f,1-r))); g=1-lmExp2(e*lmLog2(lmMax(1e-6f,1-g))); b=1-lmExp2(e*lmLog2(lmMax(1e-6f,1-b)));
        }
    }
    float y=.2126f*r+.7152f*g+.0722f*b;
    float bell=4*y*(1-y);
    float lift=bell*(m.shadows*(1-y)*(1-y)+local*m.fill*1.65f*(1-y));
    float tone=lmUnit(y+lift-m.shoulder*y*y*y*.52f);
    float sat=1, contrast=0, dr=0, dg=0, db=0;
    switch(style) {
        case 1:sat=.91f;contrast=.08f;dr=.045f;dg=.008f;db=-.054f;break;
        case 2:sat=1.11f;contrast=.06f;dr=-.037f;dg=.019f;db=.038f;break;
        case 3:sat=1.09f;contrast=.10f;dr=.022f;dg=-.019f;db=.059f;break;
        case 4:sat=0;contrast=.18f;break;
    }
    float k=m.strength;
    if(style==0){contrast=m.contrast; k=1;}
    float envelope=4*tone*(1-tone);
    tone=lmUnit(tone+contrast*k*envelope*(tone-.50f));
    float chroma=style==4?0:1+(sat-1)*k;
    if(style==0 && m.vibrance>0){
        // Vibrance: dull colours gain most, saturated ones and skin tones little.
        float mx=r>g?(r>b?r:b):(g>b?g:b), mn=r<g?(r<b?r:b):(g<b?g:b);
        float s=mx>0?(mx-mn)/mx:0;
        float skin=(r>g && g>b && s>.12f && s<.6f)?.5f:1;
        chroma=1+m.vibrance*(1-s)*(1-s)*skin;
    }
    float v[3]={(r-y)*chroma+dr*envelope*k,(g-y)*chroma+dg*envelope*k,(b-y)*chroma+db*envelope*k};
    float ratio=1;
    for(int i=0;i<3;i++){
        if(v[i]>0)ratio=lmMin(ratio,(1-tone)/v[i]);
        if(v[i]<0)ratio=lmMin(ratio,-tone/v[i]);
    }
    for(int i=0;i<3;i++)out[i]=lmUnit(tone+v[i]*ratio);
    out[3]=1;
}
static inline void lmCube(LMLight m,int style,float local,int size,float *out){
    if(!out || size<2 || size>65)return;
    float scale=1.f/(size-1);
    for(int b=0;b<size;b++)for(int g=0;g<size;g++)for(int r=0;r<size;r++){
        lmColor(r*scale,g*scale,b*scale,m,style,local,out);out+=4;
    }
}
#endif
