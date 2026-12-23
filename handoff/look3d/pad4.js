// A two-handled controller with its parts grown to the size of a thumb, lying on a table, seen from where the player sits.
import{R3,canvasTex,grain,mesh,lathe,solid,quad,area}from'./r3d.js';const D=window.Delaunator,N=v=>{const l=Math.hypot(...v)||1;return v.map(x=>x/l)};
const S=(a,b,x)=>{const t=Math.max(0,Math.min(1,(x-a)/(b-a)));return t*t*(3-2*t)};
// half outline, right side, from the far middle round to the near middle
const HALF=[[0,-56],[26,-58],[48,-70],[70,-80],[92,-82],[114,-75],[133,-55],[143,-28],[147,6],[148,44],[147,84],[144,122],[137,154],[122,170],[106,166],[97,148],[91,132],[80,124],[66,121],[52,120],[37,116],[24,108],[11,102],[0,101]];
export const AT={pod:[83,-14],stick:[54,80],sh1:[85,-98],sh2:[85,-133]};
const spline=(P,n)=>{const o=[];for(let i=0;i<P.length;i++){const g=k=>P[(i+k+P.length)%P.length],[a,b,c,d]=[g(-1),g(0),g(1),g(2)];for(let j=0;j<n;j++){const t=j/n,f=k=>.5*(2*b[k]+(c[k]-a[k])*t+(2*a[k]-5*b[k]+4*c[k]-d[k])*t*t+(3*b[k]-a[k]-3*c[k]+d[k])*t*t*t);o.push([f(0),f(1)])}}return o};
export function smooth(m,cr=.2){const K=v=>v.p.map(x=>Math.round(x*20)).join(),A=new Map,F=[];for(let i=0;i<m.t.length;i+=3){const[a,b,c]=[0,1,2].map(j=>m.v[m.t[i+j]].p),u=b.map((x,k)=>x-a[k]),w=c.map((x,k)=>x-a[k]);const n=[-(u[1]*w[2]-u[2]*w[1]),-(u[2]*w[0]-u[0]*w[2]),-(u[0]*w[1]-u[1]*w[0])];for(let j=0;j<3;j++){const k=K(m.v[m.t[i+j]]);const q=A.get(k)||[0,0,0];A.set(k,q.map((x,y)=>x+n[y]))}}for(const v of m.v){const n=A.get(K(v));if(n&&Math.hypot(...n))v.n=N(n)}return m}
export function pad3(o){const{W,H,ps1,dark}=o,w=ps1?400:560,h=Math.round(w*H/W),r=new R3(w,h,ps1);
 const tilt=(o.tilt??30)*Math.PI/180,dist=o.dist||900,scale=o.scale||1.31;r.up=[0,-1,0];const at=o.look||[0,14,0];r.cam([0,at[1]+Math.sin(tilt)*dist,Math.cos(tilt)*dist],at,1);r.f=dist*w/W*scale;r.oy=(o.cy??20)*w/W;
 r.L={amb:dark?.3:.36,dirs:[{d:N([-.42,-.5,.75]),k:.52},{d:N([.75,.3,.4]),k:.16},{d:N([0,1,.25]),k:.1}],pt:{p:[-120,-190,300],k:.5,r:320}};
 const n0=ps1?64:128,uv=1/(ps1?56:62),gA=grain(n0,214,ps1?24:24,3,.3),gB=grain(n0,222,ps1?18:13,5,.2),gR=grain(n0,205,ps1?44:38,9,.5),gT=grain(n0,150,80,12,.8);
 const body=dark?[72,73,78]:[198,196,190],btn=dark?[48,49,53]:[84,84,89],stick=dark?[43,43,46]:[70,70,74];
 const hi=ps1?12:26,lo=ps1?8:14,TZ=-62;
 // table
 const tb=mesh({tex:gT,col:dark?[74,62,50]:[86,78,70],sp:.03});for(let y=-9;y<9;y++)for(let x=-6;x<6;x++)quad(tb,x*60,y*60,60,60,TZ);tb.v.forEach(v=>{v.uv=[v.p[0]/120,v.p[1]/120];v.c=1-.5*S(150,460,Math.hypot(v.p[0],v.p[1]*.8))});r.draw(tb);
 const shade=(P,d,a,z,dx=0,dy=0)=>{let Q=P.map(p=>[p[0]+dx,p[1]+dy]);if(area(Q)<0)Q.reverse();const m=mesh({blend:'mix',lit:false,col:[0,0,0],cull:false});solid(m,Q,[[d-1,z],[d,z]],1,D);m.v.forEach(v=>v.a=a);r.draw(m)};
 const right=HALF,left=HALF.slice(1,-1).reverse().map(([x,y])=>[-x,y]),OUT=spline([...right,...left],ps1?1:2);
 for(const[d,a]of[[-14,.12],[-9,.14],[-4,.18],[1,.22],[8,.3]])shade(OUT,d,a,TZ+.5,10,12);
 // cable, a swept tube to the far edge
 {const m=mesh({tex:gR,col:dark?[40,40,43]:[92,92,96],sp:.1,gl:9,cull:false}),n=ps1?5:8,P=[];const q=ps1?14:28;for(let i=0;i<=q;i++){const t=i/q;P.push([Math.sin(t*3.6)*46*t+ t*26,-62-t*420,-22-(TZ*-1-22-5)*S(0,.28,t)])}
  const sh=mesh({blend:'mix',lit:false,col:[0,0,0],cull:false});P.forEach((p,i)=>{for(const s of[-1,1])sh.v.push({p:[p[0]+4+s*8,p[1]+3,TZ+.6],n:[0,0,1],a:.34,c:1});if(i){const k=i*2;sh.t.push(k-2,k-1,k,k,k-1,k+1)}});r.draw(sh);
  P.forEach((p,i)=>{const a=P[Math.max(0,i-1)],b=P[Math.min(q,i+1)],t=N([b[0]-a[0],b[1]-a[1],b[2]-a[2]]),s=N([-t[1],t[0],0]),u=[s[1]*t[2],-s[0]*t[2],s[0]*t[1]-s[1]*t[0]];for(let k=0;k<=n;k++){const c=Math.cos(k/n*6.2832),d=Math.sin(k/n*6.2832),nn=[0,1,2].map(j=>s[j]*c+Math.abs(j==2?1:0)*d+(j<2?u[j]*d:0));m.v.push({p:p.map((x,j)=>x+nn[j]*4.6),n:N(nn),uv:[k/n*.3,i*.6],c:1,a:1});if(i&&k)m.t.push(...[[i-1,k-1],[i-1,k],[i,k-1],[i,k-1],[i-1,k],[i,k]].map(([x,y])=>x*(n+1)+y))}});r.draw(m)}
 // shoulders sit behind the far edge, under the body's lip
 const box=(cx,cy,w2,d2)=>{const q=7;return[[cx-w2/2+q,cy-d2/2],[cx+w2/2-q,cy-d2/2],[cx+w2/2-1.5,cy-d2/2+2],[cx+w2/2,cy-d2/2+q],[cx+w2/2,cy+d2/2],[cx-w2/2,cy+d2/2],[cx-w2/2,cy-d2/2+q],[cx-w2/2+1.5,cy-d2/2+2]]};
 for(const s of[-1,1])for(const[k,A,w2,d2,z]of[[s<0?'L2':'R2',AT.sh2,86,38,-3],[s<0?'L1':'R1',AT.sh1,96,36,4]]){const dn=o.down?.includes(k)?-6:0,K=box(s*A[0],A[1],w2,d2);const m=mesh({tex:gB,col:dark?btn:[100,100,105],sp:.12,gl:12});solid(m,K,[[0,-44,.45],[0,z-7+dn,.8],[2,z-2+dn,1.12],[6,z+dn,1]],uv*1.3,D,ps1?0:16);smooth(m);r.draw(m);const t=mesh({tex:word(k,dark?'#a3a5ac':'#dcdce0',ps1),blend:'mix',bias:.004,lit:false,col:[225,225,225]});quad(t,s*A[0]-20,A[1]-d2/2+(k[1]=='1'?6:9),40,20,z+.7+dn);r.draw(t)}
 // body: a rounded solid, then its top is shaped
 const pods=[[-1],[1]].map(([s])=>[s*AT.pod[0],AT.pod[1]]),stk=[[-1],[1]].map(([s])=>[s*AT.stick[0],AT.stick[1]]),PR=56,SR=33;
 const f=(x,y)=>{let z=-.0021*Math.max(0,y-70)**2-.0016*Math.max(0,-y-46)**2-.00035*Math.max(0,Math.abs(x)-105)**2;const arch=5*(1-S(0,56,Math.abs(x)))*S(-80,-30,y)*(1-S(30,75,y));z+=arch*.2;for(const p of pods){const k=1-S(PR+2,PR+24,Math.hypot(x-p[0],y-p[1]));z=z*(1-k)+7*k}for(const p of stk){const k=1-S(SR+2,SR+18,Math.hypot(x-p[0],y-p[1]));z=z*(1-k)+3*k}return z};
 const b=mesh({tex:gA,col:body,sp:.1,gl:9});b.shade=(x,y)=>{let k=1;for(const[c,R]of[...pods.map(p=>[p,PR+4]),...stk.map(p=>[p,SR+3])]){const q=Math.hypot(x-c[0],y-c[1])-R;if(q>-6&&q<12)k=Math.min(k,.88+.12*Math.max(0,q)/12)}return k};
 solid(b,OUT,[[14,-54,.35],[4,-48,.42],[0,-34,.6],[.4,-21,.84],[2.4,-10,.96],[5.4,-3.2,1],[9,0,1]],uv,D,ps1?34:17,[...pods.map(p=>[...p,PR,hi]),...stk.map(p=>[...p,SR,hi])]);
 b.v.forEach(v=>{const q=f(v.p[0],v.p[1]);v.p[2]=Math.max(TZ+1,v.p[2]+q*(v.p[2]>-30?1:.8))});smooth(b);r.draw(b);
 // seam round the middle of the shell
 const zp=7,zs=3;
 for(const c of pods){const m=mesh({tex:gA,col:body.map(v=>v*.96),sp:.08,gl:10,cull:false});lathe(m,...c,[[PR+1.5,zp-1.2,.9],[PR,zp+.4,.95],[PR-2.5,zp+1.6,1.06],[PR-6,zp+.6,1],[PR-9,zp-4,.8],[PR-15,zp-6,.84],[0,zp-6,.93]],hi,uv);r.draw(m)}
 for(const c of stk){const m=mesh({tex:gA,col:body.map(v=>v*.92),sp:.08,gl:10,cull:false});lathe(m,...c,[[SR+1.5,zs-1.2,.9],[SR,zs+.4,1],[SR-1.5,zs+3,1.1],[SR-4,zs+2.6,1],[SR-6,zs-3,.58],[SR-7,zs-14,.3],[0,zs-17,.2]],hi,uv);r.draw(m)}
 const blob=(x,y,R,z,a,dx=3,dy=3)=>{const m=mesh({blend:'mix',lit:false,col:[0,0,0],cull:false});lathe(m,x+dx,y+dy,[[R*1.3,z],[R*.9,z],[0,z]],hi,1);m.v.forEach(v=>v.a=Math.hypot(v.p[0]-x-dx,v.p[1]-y-dy)>R*1.1?0:a);r.draw(m)};
 const zb=zp-6;
 for(const[a,k]of[[0,'u'],[Math.PI/2,'r'],[Math.PI,'d'],[-Math.PI/2,'l']]){const dn=o.down?.includes(k)?-4:0,R=p=>{const c=Math.cos(a),q=Math.sin(a);return[pods[0][0]+p[0]*c-p[1]*q,pods[0][1]+p[0]*q+p[1]*c]};
  const K=[[-13,-42],[-10,-45],[10,-45],[13,-42],[13,-19],[2,-7],[-2,-7],[-13,-19]].map(R);shade(K,-3,.3,zb+.4,3,4);shade(K,0,.3,zb+.5,2,3);const m=mesh({tex:gB,col:btn,sp:.13,gl:9});solid(m,K,[[0,zb,.5],[0,zb+8+dn,.85],[1.2,zb+10.5+dn,1.15],[4,zb+11.6+dn,1]],uv*1.4,D);smooth(m);r.draw(m);
  const t=mesh({tex:arrow,blend:'mix',lit:false,bias:.003});[[-6.5,-38],[6.5,-38],[6.5,-25],[-6.5,-25]].map(R).forEach((p,j)=>t.v.push({p:[...p,zb+12+dn],n:[0,0,1],uv:[[0,0],[1,0],[1,1],[0,1]][j]}));t.t.push(0,2,1,0,3,2);r.draw(t)}
 for(const[k,dx,dy,col]of[['t',0,-31,'#5cbd9f'],['o',31,0,'#d66f6c'],['x',0,31,'#8aa1d8'],['s',-31,0,'#cb90ba']]){const x=pods[1][0]+dx,y=pods[1][1]+dy,dn=o.down?.includes(k)?-6:0,R=o.br||17;blob(x,y,R,zb+.5,.5);
  const m=mesh({tex:gB,col:btn,sp:.16,gl:14,cull:false});lathe(m,x,y,[[R,zb,.45],[R,zb+9+dn,.85],[R-1.2,zb+11.6+dn,1.15],[R-4,zb+13+dn,1.06],[R*.4,zb+13.7+dn,1],[0,zb+13.8+dn,1]],hi,uv*1.4);r.draw(m);const t=mesh({tex:sym(k,col,ps1),blend:'mix',lit:false,col:[235,235,235],bias:.004});quad(t,x-R*.68,y-R*.68,R*1.36,R*1.36,zb+14.1+dn);r.draw(t)}
 // select, start, light, menu
 const small=(K,k)=>{const dn=o.down?.includes(k)?-2:0;shade(K,0,.35,1.6,1.5,2.5);const m=mesh({tex:gR,col:btn,sp:.1,gl:9});solid(m,K,[[0,-2,.55],[0,4.6+dn,.9],[1.3,6.2+dn,1.12],[3,6.6+dn,1]],uv*1.6,D);r.draw(m)},Y=46;
 small([[-31,Y-5],[-10,Y-5],[-8,Y-3],[-8,Y+5],[-10,Y+7],[-31,Y+7],[-33,Y+5],[-33,Y-3]],'se');small([[9,Y-6],[11,Y-7],[31,Y],[31,Y+2],[11,Y+9],[9,Y+8]],'st');
 const ink=dark?'#a5a7ae':'#55565a';for(const[t,x]of[['SELECT',-20],['START',20]]){const m=mesh({tex:word(t,ink,ps1),blend:'mix',lit:false,bias:.003});quad(m,x*.95-22,Y-19.5,44,12.4,6.8);r.draw(m)}
 {const l=mesh({col:[232,54,44],lit:false});solid(l,[[-8,-34],[8,-34],[8,-30],[-8,-30]],[[0,0,.6],[.8,3.4,1]],uv,D);r.draw(l);const g=mesh({blend:'add',lit:false,col:[120,18,12],cull:false});lathe(g,0,-32,[[17,3],[0,3]],12,1);g.v.forEach(v=>v.a=Math.hypot(v.p[0],v.p[1]+32)>10?0:.6);r.draw(g);const m=mesh({tex:word('MENU',ink,ps1),blend:'mix',lit:false,bias:.003});quad(m,-24,-26,48,13.5,5);r.draw(m)}
 // sticks: neck, then a rubber cap with a rim and a dish
 for(const[c,t]of[[stk[0],o.tl||[0,0]],[stk[1],o.tr||[0,0]]]){const lean=v=>{const q=(v.p[2]-zs+16)*.42;v.p[0]+=t[0]*q;v.p[1]+=t[1]*q;v.p[2]-=((v.p[0]-c[0])*t[0]+(v.p[1]-c[1])*t[1])*.28*(v.p[2]>8?1:0)};const nk=mesh({col:stick.map(v=>v*.75),cull:false});lathe(nk,...c,[[20,zs-15,.4],[13,zs-6,.6],[9,14,.8]],lo,uv);nk.v.forEach(lean);r.draw(nk);blob(c[0]+t[0]*9,c[1]+t[1]*9,24,zs+2,.4,5,7);
  const m=mesh({tex:gR,col:stick,sp:.16,gl:7,cull:false});lathe(m,...c,[[10,13,.4],[22,17,.55],[25,21,.8],[25,25,1.02],[23,27.6,1.25],[20,27,1.1],[16,24.8,.86],[8,23.4,.94],[0,23.2,1]],hi,uv*2);m.v.forEach(lean);r.draw(m)}
 r.hit=Object.fromEntries([['pod0',...pods[0]],['pod1',...pods[1]],['st0',...stk[0]],['st1',...stk[1]]].map(([k,x,y])=>{const q=r.proj([x,y,8]);return[k,[q[0]*W/w,q[1]*W/w]]}));return r}
const arrow=canvasTex(32,32,g=>{g.fillStyle='#000000a0';g.beginPath();g.moveTo(16,6);g.lineTo(27,25);g.lineTo(5,25);g.fill();g.fillStyle='#ffffff2a';g.fillRect(5,25,22,2)});
const word=(t,c,ps1)=>canvasTex(ps1?64:128,Math.round((ps1?64:128)*(t.length>2?18/64:.5)),(g,w,h)=>{g.scale(w/128,w/128);g.fillStyle=c;g.font=`700 ${t.length>2?25:42}px "Liberation Sans",Arial`;g.textAlign='center';g.textBaseline='middle';g.fillText(t,64,h/(w/128)/2+2)});
const sym=(k,col,ps1)=>canvasTex(ps1?32:64,ps1?32:64,(g,q)=>{g.scale(q/64,q/64);g.strokeStyle=col;g.lineWidth=ps1?7:5.6;g.beginPath();if(k=='t'){g.moveTo(32,8);g.lineTo(57,50);g.lineTo(7,50);g.closePath()}if(k=='o')g.arc(32,32,23,0,7);if(k=='x'){g.moveTo(11,11);g.lineTo(53,53);g.moveTo(53,11);g.lineTo(11,53)}if(k=='s')g.rect(11,11,42,42);g.stroke()});
