// Small software 3D renderer in the manner of the consoles: vertex lighting,
// small textures, z-buffer. ps1: whole-pixel corners, affine textures, no
// filtering, 15-bit colour with a 4x4 dither. ps2: bilinear, 24-bit.
const D4=[-4,0,-3,1,2,-2,3,-1,-3,1,-4,0,3,-1,2,-2];
export class R3{
 constructor(w,h,ps1){this.w=w;this.h=h;this.ps1=ps1;this.c=new Float32Array(w*h*3);this.z=new Float32Array(w*h).fill(-1e9);this.tris=0}
 cam(eye,at,fov){const s=(a,b)=>[a[0]-b[0],a[1]-b[1],a[2]-b[2]],n=a=>{const l=Math.hypot(...a);return a.map(v=>v/l)},x=(a,b)=>[a[1]*b[2]-a[2]*b[1],a[2]*b[0]-a[0]*b[2],a[0]*b[1]-a[1]*b[0]];
  this.eye=eye;const f=n(s(at,eye)),r=n(x(f,this.up||[0,-1,0])),u=x(f,r);this.V=[r.map(v=>-v),u,f];this.f=this.h/2/Math.tan(fov/2)}
 proj(p){const d=[p[0]-this.eye[0],p[1]-this.eye[1],p[2]-this.eye[2]],[r,u,f]=this.V;const X=d[0]*r[0]+d[1]*r[1]+d[2]*r[2],Y=d[0]*u[0]+d[1]*u[1]+d[2]*u[2],Z=d[0]*f[0]+d[1]*f[1]+d[2]*f[2];
  let sx=this.w/2+X/Z*this.f+(this.ox||0),sy=this.h/2+Y/Z*this.f+(this.oy||0);if(this.ps1){sx=Math.round(sx);sy=Math.round(sy)}return[sx,sy,1/Z]}
 light(p,n,m){const L=this.L;let d=L.amb;for(const l of L.dirs){const k=n[0]*l.d[0]+n[1]*l.d[1]+n[2]*l.d[2];d+=Math.max(0,k)*l.k}
  let s=0;if(L.pt){const v=[L.pt.p[0]-p[0],L.pt.p[1]-p[1],L.pt.p[2]-p[2]],q=Math.hypot(...v);d+=L.pt.k*Math.max(0,(v[0]*n[0]+v[1]*n[1]+v[2]*n[2])/q)*Math.min(1,(L.pt.r/q)**2);
   const e=[this.eye[0]-p[0],this.eye[1]-p[1],this.eye[2]-p[2]],E=Math.hypot(...e),hx=[v[0]/q+e[0]/E,v[1]/q+e[1]/E,v[2]/q+e[2]/E],H=Math.hypot(...hx);s=Math.max(0,(hx[0]*n[0]+hx[1]*n[1]+hx[2]*n[2])/H)**(m.gl||10)*(m.sp||0)*255}
  return[d,s]}
 // mesh: {v:[{p,n,uv,c,a}], t:[i,j,k,...], tex, col, blend, sp, gl, lit}
 draw(m){const T=m.t;const o=m.v.map(v=>{const q=this.proj(v.p),[d,s]=m.lit===false?[1,0]:this.light(v.p,v.n,m),c=v.c??1,k=m.col||[255,255,255];return[q[0],q[1],q[2],...k.map(x=>(x*d+s)*c),v.uv?.[0]||0,v.uv?.[1]||0,v.a??1]});
  for(let i=0;i<T.length;i+=3)this.tri(o[T[i]],o[T[i+1]],o[T[i+2]],m)}
 tri(a,b,c,m){let A=(b[0]-a[0])*(c[1]-a[1])-(b[1]-a[1])*(c[0]-a[0]);if(!A)return;if(m.cull!==false&&A>0===!m.flip)return;if(A<0){[b,c]=[c,b];A=-A}this.tris++;
  const{w,h,ps1}=this,x0=Math.max(0,Math.ceil(Math.min(a[0],b[0],c[0])-.5)),x1=Math.min(w-1,Math.floor(Math.max(a[0],b[0],c[0])-.5)),y0=Math.max(0,Math.ceil(Math.min(a[1],b[1],c[1])-.5)),y1=Math.min(h-1,Math.floor(Math.max(a[1],b[1],c[1])-.5)),t=m.tex,al=m.alpha??1;
  for(let y=y0;y<=y1;y++)for(let x=x0;x<=x1;x++){const px=x+.5,py=y+.5;let u=((c[0]-b[0])*(py-b[1])-(c[1]-b[1])*(px-b[0]))/A,v=((a[0]-c[0])*(py-c[1])-(a[1]-c[1])*(px-c[0]))/A,q=1-u-v;if(u<0||v<0||q<0)continue;
   const z=u*a[2]+v*b[2]+q*c[2],i=y*w+x;if(z*(1+(m.bias||0))<this.z[i])continue;
   let r=u*a[3]+v*b[3]+q*c[3],g=u*a[4]+v*b[4]+q*c[4],bl=u*a[5]+v*b[5]+q*c[5],k=al*(u*a[8]+v*b[8]+q*c[8]);
   if(t){let U,W;if(ps1){U=u*a[6]+v*b[6]+q*c[6];W=u*a[7]+v*b[7]+q*c[7]}else{U=(u*a[6]*a[2]+v*b[6]*b[2]+q*c[6]*c[2])/z;W=(u*a[7]*a[2]+v*b[7]*b[2]+q*c[7]*c[2])/z}
    const s=tex(t,U,W,!ps1&&!m.near);r*=s[0]/255;g*=s[1]/255;bl*=s[2]/255;k*=s[3]/255;if(k<.02)continue}
   if(!m.blend)this.z[i]=z;const j=i*3,C=this.c;if(m.blend=='add'){C[j]+=r*k;C[j+1]+=g*k;C[j+2]+=bl*k}else{C[j]+=(r-C[j])*k;C[j+1]+=(g-C[j+1])*k;C[j+2]+=(bl-C[j+2])*k}}}
 out(cv){cv.width=this.w;cv.height=this.h;const g=cv.getContext('2d'),I=g.createImageData(this.w,this.h);for(let i=0,j=0;i<this.w*this.h;i++,j+=4)for(let k=0;k<3;k++){let v=this.c[i*3+k];if(this.ps1){v=Math.max(0,Math.min(255,v+D4[(i/this.w&3)*4+(i%this.w&3)]));v&=0xf8;v|=v>>5}I.data[j+k]=v;I.data[j+3]=255}g.putImageData(I,0,0);return g}}
const O=[0,0,0,0];
function tex(t,u,v,lin){const{w,h,d}=t,wr=t.clamp?(a,n)=>a<0?0:a>=n?n-1:a:(a,n)=>((a%n)+n)%n;u*=w;v*=h;if(!lin){const i=(wr(Math.floor(v),h)*w+wr(Math.floor(u),w))*4;return[d[i],d[i+1],d[i+2],d[i+3]]}
 u-=.5;v-=.5;const x=Math.floor(u),y=Math.floor(v),fx=u-x,fy=v-y,r=[0,0,0,0];for(const[X,Y,k]of[[x,y,(1-fx)*(1-fy)],[x+1,y,fx*(1-fy)],[x,y+1,(1-fx)*fy],[x+1,y+1,fx*fy]]){const i=(wr(Y,h)*w+wr(X,w))*4;for(let c=0;c<4;c++)r[c]+=d[i+c]*k}return r}
// textures
export function canvasTex(w,h,f,clamp=true){const c=new OffscreenCanvas(w,h),g=c.getContext('2d');f(g,w,h);return{w,h,d:g.getImageData(0,0,w,h).data,clamp}}
export function grain(n,base,amt,seed=1,fine=.55){let s=seed*9973+7;const rnd=()=>(s=(s*1103515245+12345)&0x7fffffff)/0x7fffffff;const a=Float32Array.from({length:n*n},rnd),at=(A,x,y)=>A[((y+n)%n)*n+(x+n)%n],b=new Float32Array(n*n);
 for(let y=0;y<n;y++)for(let x=0;x<n;x++){let q=0;for(let j=-1;j<2;j++)for(let i=-1;i<2;i++)q+=at(a,x+i,y+j);b[y*n+x]=q/9*.55+at(a,x,y)*.2+(at(a,x+1,y)+at(a,x,y+1))*.125}
 const d=new Uint8ClampedArray(n*n*4);for(let y=0;y<n;y++)for(let x=0;x<n;x++){const e=(at(b,x+1,y+1)-at(b,x-1,y-1))*2.2+(at(a,x,y)-.5)*fine,v=base+e*amt;d.set([v,v,v,255],(y*n+x)*4)}return{w:n,h:n,d}}
// shapes. z is up, y is down the screen
const add=(m,p,n,uv,c=1,a=1)=>m.v.push({p,n,uv,c,a})-1;
export const mesh=o=>({v:[],t:[],...o});
export function lathe(m,cx,cy,prof,n,uvk,sx=1,rot=0){let prev;for(const[i,[r,z,ao=1,hard]]of prof.entries()){const pA=prof[i-1]||prof[i],pB=prof[i+1]||prof[i];
  const nr=(A,B)=>{const dr=B[0]-A[0],dz=B[1]-A[1],l=Math.hypot(dr,dz)||1;return[-dz/l,dr/l]};
  const mk=([a,b])=>{if(b<-.0001&&0)b=-b;const l=Math.hypot(a,b)||1,ring=[];for(let k=0;k<=n;k++){const t=(k+.5)/n*Math.PI*2+rot,c=Math.cos(t),s=Math.sin(t);ring.push(add(m,[cx+c*r*sx,cy+s*r,z],[-c*a/l,-s*a/l,-b/l],[(cx+c*r)*uvk,(cy+s*r)*uvk],ao))}return ring};
  const n0=nr(pA,prof[i]),n1=nr(prof[i],pB);let r0,r1;if(i==0)r0=r1=mk(n1);else if(i==prof.length-1)r0=r1=mk(n0);else if(hard){r0=mk(n0);r1=mk(n1)}else r0=r1=mk([(n0[0]+n1[0]),(n0[1]+n1[1])]);
  if(prev)for(let k=0;k<n;k++)m.t.push(prev[k],prev[k+1],r0[k],r0[k],prev[k+1],r0[k+1]);prev=r1}return m}
export function inset(P,d){const n=P.length;return P.map((p,i)=>{const a=P[(i+n-1)%n],b=P[(i+1)%n],e=(u,v)=>{const l=Math.hypot(v[0]-u[0],v[1]-u[1])||1;return[-(v[1]-u[1])/l,(v[0]-u[0])/l]},x=e(a,p),y=e(p,b),s=[x[0]+y[0],x[1]+y[1]],l=s[0]*s[0]+s[1]*s[1]||1,k=Math.min(2/l,1.6);return[p[0]+s[0]*k*d,p[1]+s[1]*k*d]})}
export const area=P=>P.reduce((s,p,i)=>{const q=P[(i+1)%P.length];return s+p[0]*q[1]-p[1]*q[0]},0);
// solid with rounded edge. rings: [inset, z, ao]; top filled with points inside so that light varies
export function solid(m,P,rings,uvk,D,step=0,hole=[]){if(area(P)<0)P=[...P].reverse();const R=rings.map(([d,z,ao=1])=>({P:inset(P,d),z,ao,d}));const N=P.length,on=P.map((p,i)=>{const a=P[(i+N-1)%N],b=P[(i+1)%N],l=Math.hypot(b[0]-a[0],b[1]-a[1])||1;return[(b[1]-a[1])/l,-(b[0]-a[0])/l]});let prev;
 R.forEach((r,i)=>{const A=R[i-1]||r,B=R[i+1],sl=(X,Y)=>{const dd=Y.d-X.d,dz=Y.z-X.z,l=Math.hypot(dd,dz)||1;return[dz/l,dd/l]};let n0=i?sl(A,r):sl(r,B),n1=B?sl(r,B):[0,1],k=[n0[0]+n1[0],n0[1]+n1[1]],l=Math.hypot(...k)||1;
  const ring=r.P.map((p,j)=>add(m,[p[0],p[1],r.z],[on[j][0]*k[0]/l,on[j][1]*k[0]/l,k[1]/l],[p[0]*uvk,p[1]*uvk],r.ao));if(prev)for(let j=0;j<N;j++){const q=(j+1)%N;m.t.push(prev[j],ring[j],prev[q],prev[q],ring[j],ring[q])}prev=ring});
 const top=R.at(-1),ins=(p)=>{let c=false;for(let i=0,j=N-1;i<N;j=i++){const a=top.P[i],b=top.P[j];if(a[1]>p[1]!=b[1]>p[1]&&p[0]<(b[0]-a[0])*(p[1]-a[1])/(b[1]-a[1])+a[0])c=!c}return c};
 const of={},pts=top.P.map(p=>[...p]),ids=[...prev],near=p=>top.P.some(q=>Math.hypot(q[0]-p[0],q[1]-p[1])<step*.5);
 if(step){const xs=P.map(p=>p[0]),ys=P.map(p=>p[1]);for(let y=Math.min(...ys)+step/2;y<Math.max(...ys);y+=step)for(let x=Math.min(...xs)+step/2;x<Math.max(...xs);x+=step){const p=[x,y];if(ins(p)&&!near(p)&&!hole.some(h=>Math.hypot(h[0]-x,h[1]-y)<h[2]+step*.45)){pts.push(p);ids.push(-1)}}
  hole.forEach(([hx,hy,hr,n],q)=>{for(let k=0;k<n;k++){const t=(k+.5)/n*Math.PI*2;of[pts.length]=q+1;pts.push([hx+Math.cos(t)*hr,hy+Math.sin(t)*hr]);ids.push(-1)}})}
 pts.forEach((p,i)=>{if(ids[i]<0)ids[i]=add(m,[p[0],p[1],top.z],[0,0,1],[p[0]*uvk,p[1]*uvk],m.shade?m.shade(p[0],p[1]):1);else if(m.shade)m.v[ids[i]].c*=m.shade(p[0],p[1])});
 const T=new D(Float64Array.from(pts.flat())).triangles;for(let i=0;i<T.length;i+=3){const[a,b,c]=[T[i],T[i+1],T[i+2]].map(j=>pts[j]),g=[(a[0]+b[0]+c[0])/3,(a[1]+b[1]+c[1])/3];if(!ins(g)||hole.some(h=>{const n=h[3],q=Math.hypot(g[0]-h[0],g[1]-h[1]);if(q>=h[2])return false;const t=(Math.atan2(g[1]-h[1],g[0]-h[0])/Math.PI/2*n-.5+n*2)%1;return q*Math.cos((t-.5)*2*Math.PI/n)<h[2]*Math.cos(Math.PI/n)-1e-6}))continue;const cr=(b[0]-a[0])*(c[1]-a[1])-(b[1]-a[1])*(c[0]-a[0]);cr>0?m.t.push(ids[T[i]],ids[T[i+2]],ids[T[i+1]]):m.t.push(ids[T[i]],ids[T[i+1]],ids[T[i+2]])}return m}
export function quad(m,x,y,w,h,z,c=1,a=1){const i=m.v.length;for(const[u,v]of[[0,0],[1,0],[1,1],[0,1]])add(m,[x+u*w,y+v*h,z],[0,0,1],[u,v],c,a);m.t.push(i,i+2,i+1,i,i+3,i+2);return m}
