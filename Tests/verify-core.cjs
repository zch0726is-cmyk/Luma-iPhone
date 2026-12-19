const assert=require('node:assert/strict'),fs=require('node:fs')
const mod=new WebAssembly.Module(fs.readFileSync(process.argv[2]||'light.wasm'))
const c=new WebAssembly.Instance(mod).exports
const W=144,H=192,N=W*H,bytes=new Uint8Array(c.memory.buffer,c.buffer(),8*N)
let n=0
function check(ok,label){assert(ok,label);n++}
const face=[.25,.25,.5,.5]
function measure(px,faces=[],iso=60,time=.005,motion=0) {
 for(let y=0;y<H;y++)for(let x=0;x<W;x++){
   const t=px(x,y)
   bytes.set([t,t,t,255],4*(y*W+x))
 }
 faces.forEach((r,i)=>c.region(i,...r))
 const ptr=c.measure(W,H,faces.length,faces.length?1:0,iso,time,motion)
 const [mean,low,mid,high,white,nearWhite,clipped,warmth,subject,detail,ev,shadows,shoulder,fill,strength,moving]=new Float32Array(c.memory.buffer,ptr,16)
 return {mean,low,mid,high,white,nearWhite,clipped,warmth,subject,detail,ev,shadows,shoulder,fill,strength,moving,flags:c.flags()}
}
const area=(x,y)=>x>=36&&x<108&&y>=48&&y<144
const back=(x,y)=>area(x,y)?68:252
const m=measure(back,[face])
check(m.flags===1 && m.ev>0 && m.fill>0.12,'backlight face protection')
const base=68
c.paint(W,H,1,1)
const yAt=(x,y)=>{let i=4*(y*W+x);return Math.round(.2126*bytes[i]+.7152*bytes[i+1]+.0722*bytes[i+2])}
const lifted=yAt(72,96),windowLevel=yAt(0,0)
check(lifted>base && lifted<132 && windowLevel<252 && windowLevel>220,'local lift, highlight shoulder')
const scene=measure(back)
check(scene.ev<0 && !scene.fill,'bright background with no subject')
const dim=measure(()=>32,[face],1800,1/18)
check(!!(dim.flags&2) && dim.ev<=.12 && dim.strength<m.strength+.15,'low light')
const bright=measure(()=>210,[face])
check(bright.ev<0 && bright.fill===0,'bright face')
const group=measure((x,y)=>x<W/2?55:180,[[.02,.2,.20,.2],[.52,.1,.46,.8]])
check(group.subject>.34&&group.subject<.47,'group face weighting')
const move=measure(()=>74,[face],200,1/45,.9)
check(move.ev<=.061 && move.moving>.54,'moving subject')
const checker=(x,y)=>((x>>2)^(y>>2))&1?176:80
const sharp=measure(checker,[face]),a=c.rankPhoto(.7,0)
const weak=measure((x,y)=>checker(x,y)>100?135:121,[face]),b=c.rankPhoto(.7,0)
check(a>b+.025 && sharp.detail>weak.detail,'sharpness ranking')
check(c.rankPhoto(.8,0)>c.rankPhoto(.5,0)+.025,'vision face quality scoring')
check(c.rankPhoto(.8,1)<c.rankPhoto(.5,0),'missing person penalty')
bytes.copyWithin(4*N,0,4*N)
check(c.difference(N)===0,'stationary')
for(let i=0;i<N*4;i+=4)for(let j=0;j<3;j++)bytes[i+j]+=20
check(c.difference(N)===0,'global exposure change')
for(let i=0;i<N*4;i+=8)for(let j=0;j<3;j++)bytes[i+j]=30
check(c.difference(N)>.7,'frame motion')
for(const light of [0,8,35,65,125,185,220,245,255]){
 const meter=measure((x,y)=>area(x,y)?light:255-light,[face])
 check(meter.ev>=-.61&&meter.ev<=.56,'bounded bias')
 for(let style=0;style<=4;style++){
  c.cube(style,33)
  const table=new Float32Array(c.memory.buffer,c.buffer(),33**3*4)
  check(table.every(x=>x>=0&&x<=1),'bounded LUT')
  let prev=-1
  for(let j=0;j<33;j++){
    let i=(j*33*33+j*33+j)*4
    let Y=.2126*table[i]+.7152*table[i+1]+.0722*table[i+2]
    check(Y>prev,'monotonic gray scale');prev=Y
  }
 }
}
console.log(JSON.stringify({passed:n,backlight:{oldEV:-.45,newEV:m.ev,faceBefore:base,faceAfter:lifted,backgroundBefore:252,backgroundAfter:windowLevel},sameSceneWithoutFace:scene.ev,group:group.subject,sharpScore:a,weakScore:b},null,2))
