#ifndef LUMA_LIGHT_H
#define LUMA_LIGHT_H
// Shared portable engine. The input is upright, top row first, display-referred sRGB RGBA.
typedef struct { float x, y, w, h; } LMRegion;
typedef struct {
    float mean, low, mid, high, white, nearWhite, clipped, warmth, subject, detail;
    float ev, shadows, shoulder, fill, strength, motion;
    int count, backlit, dark;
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

// `bias` is the exposure offset (EV) the frame was taken with, relative to the device's own
// auto exposure. Exposure decisions are made on statistics shifted back to bias 0, so the
// returned ev is an absolute target that does not drift as the camera applies it.
// Tone fields (shadows, fill, strength...) describe the pixels as they are. Stills pass 0.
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
    float envelope=4*tone*(1-tone);
    tone=lmUnit(tone+contrast*k*envelope*(tone-.50f));
    float chroma=style==4?0:1+(sat-1)*k;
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
