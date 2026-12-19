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
static inline LMLight lmMeasure(const unsigned char *pixels, int w,int h,
                                const LMRegion *boxes,int count,int faces,
                                float iso,float seconds,float motion) {
    LMLight m={0};
    if(!pixels || w<4 || h<4 || w>8192 || h>8192)return m;
    int hist[256]={0},n=w*h, whites=0,hot=0;
    double sum=0, warm=0;
    for(int i=0;i<n;i++){
        const unsigned char *p=pixels+4*i;
        int y=lmY(p);
        hist[y]++; sum+=y; warm+=(int)p[0]-p[2];
        whites+=y>=234;
        hot+=(y>=251 || ((p[0]>=254 || p[1]>=254 || p[2]>=254) && y>190));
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
    m.dark=(m.mid<.21f && m.mean<.32f) || (iso>=700 && seconds>=.022f && m.mean<.49f);
    m.backlit=m.count && m.subject<.47f && m.high-m.subject>.34f && m.high>.71f;
    // Absolute, bounded bias targets. Preserve intentional darkness and near-white paper.
    float bias=0;
    if(m.count && faces){
        bias=lmMin(.55f,lmMax(-.45f,(.49f-m.subject)*1.75f));
        if(m.backlit)bias+=.12f;
        bias-=lights*(m.backlit?.32f:.42f);
        if(m.subject<.35f && m.backlit)bias=lmMax(.04f,bias);
    }else{
        if(m.count && m.backlit)bias=.18f;
        else if(m.mid<.34f && !m.dark)bias=.13f;
        bias-=lights*(m.mid>.80f?.28f:.58f);
    }
    if(m.dark)bias=lmMin(bias,.12f)-.08f*noise;
    if(m.motion>.55f && seconds>.012f)bias=lmMin(bias,.06f);
    m.ev=lmMin(.55f,lmMax(-.60f,bias));
    float range=lmLevel(m.high-m.low,.42f,.9f);
    m.shadows=lmMin(.14f,(.035f*range+.06f*lmLevel(.43f-m.mid,0,.27f))*(1-.65f*noise));
    if(m.dark)m.shadows*=.55f;
    m.shoulder=lmMin(.16f,.075f*lmLevel(m.white,.88f,1)+.085f*lights);
    m.fill=m.count && faces?lmMin(.225f,lmMax(0,(.48f-m.subject)*.75f))*(1-.38f*noise):0;
    m.strength=lmMax(.22f,.83f-.27f*lights-.23f*noise-(faces?.13f:0)-.18f*lmLevel(lmAbs(m.warmth),.10f,.25f));
    return m;
}

// Compare detail after a noise floor. Only use the Vision face metric on matched subjects.
static inline float lmRank(LMLight m,float faceQuality,int missing) {
    float detail=m.detail/(m.detail+16);
    float score=faceQuality>=0?.65f*lmUnit(faceQuality)+.35f*detail:detail;
    return score-.21f*lmUnit(m.clipped*5)-.25f*lmLevel(lmAbs(m.subject-.48f),.21f,.47f)
           -.45f*lmMin(2,(float)missing);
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
