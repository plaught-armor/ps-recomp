import{R3,canvasTex,grain,mesh,lathe,solid,quad}from'./r3d.js';const D=window.Delaunator;
export function pad(o){const{W,H,ps1,dark}=o,s=ps1?.9:1,w=Math.round((ps1?400:560)),h=Math.round(w*H/W),r=new R3(w,h,ps1);
 r.up=[0,-1,0];r.cam([W/2,H/2+330,1500],[W/2,H/2+4,0],2*Math.atan(H/2/1500));r.f*=1.03;
 const n=v=>{const l=Math.hypot(...v);return v.map(x=>x/l)};r.L={amb:dark?.34:.4,dirs:[{d:n([-.45,-.62,.64]),k:.5},{d:n([.7,.35,.5]),k:.14}],pt:{p:[W*.2,-90,330],k:.5,r:330}};
 // table
 const N=ps1?64:128,gA=grain(N,214,ps1?24:26,3,.3),gB=grain(N,222,ps1?18:15,5,.2),gR=grain(N,205,ps1?44:40,9,.5),gT=grain(N,150,70,12,.8);const uv=1/(ps1?60:66);
 const body=dark?[70,71,76]:[196,194,188],btn=dark?[50,51,55]:[86,86,91],stick=dark?[44,44,47]:[72,72,76];
 const tb=mesh({tex:gT,col:dark?[62,56,50]:[74,70,66],sp:.02});for(let y=0;y<8;y++)for(let x=0;x<6;x++){quad(tb,W/6*x-20*(x==0),H/8*y-30*(y==0),W/6+30*(x==5||x==0),H/8+40*(y==7||y==0),-46)}tb.v.forEach(v=>v.uv=[v.p[0]/130,v.p[1]/130]);r.draw(tb);
 // outline of a two-handled pad made tall
 const P=o.outline(W,H);const shd=mesh({blend:'mix',lit:false,col:[0,0,0]});for(const[d,a]of[[-16,.18],[-9,.25],[-2,.35]])solidShadow(shd,P,d,a);r.draw(shd);
 const C=o.at,pr=o.r;const lo=ps1?10:20,hi=ps1?12:28;
 const ao=(x,y)=>{let k=1;for(const[c,R]of[[C.dp,84],[C.fb,84],[C.ls,58],[C.rs,58]]){const q=Math.hypot(x-c[0],y-c[1])-R;if(q>0&&q<16)k=Math.min(k,.86+.14*q/16)}return k};
 const b=mesh({tex:gA,col:body,sp:.07,gl:14});b.shade=ao;solid(b,P,[[-1,-44,.5],[-3,-22,.72],[0,-8,.95],[4,-1,1],[10,3,1]],uv,D,ps1?52:34,[[...C.dp,80,hi],[...C.fb,80,hi],[...C.ls,54,hi],[...C.rs,54,hi]]);r.draw(b);
 // seam and cable
 // dishes: shallow for pad and buttons, deep for the sticks
 for(const c of[C.dp,C.fb]){const m=mesh({tex:gA,col:body.map(v=>v*.97),sp:.06,gl:12,cull:false});lathe(m,...c,[[80,3,.96],[77,5,1.05],[73,4,1],[69,-1,.8],[62,-3,.82],[0,-3,.9]],hi,uv);r.draw(m)}
 for(const c of[C.ls,C.rs]){const m=mesh({tex:gA,col:body.map(v=>v*.93),sp:.07,gl:12,cull:false});lathe(m,...c,[[54,3,1],[52,6,1.08],[48,6,1],[45,0,.62],[43,-18,.34],[0,-24,.22]],hi,uv);r.draw(m)}
 const blob=(x,y,R,z,a,dx=3,dy=5)=>{const m=mesh({blend:'mix',lit:false,col:[0,0,0]});lathe(m,x+dx,y+dy,[[R*1.22,z],[R*.92,z],[0,z]],hi,1);m.v.forEach(v=>{const q=Math.hypot(v.p[0]-x-dx,v.p[1]-y-dy);v.a=q>R*1.1?0:a});m.cull=false;r.draw(m)};
 // d-pad: one rubbery cross showing as four keys
 for(const[a,k]of[[0,'u'],[Math.PI/2,'r'],[Math.PI,'d'],[-Math.PI/2,'l']]){const dn=o.down?.includes(k)?-5:0,R=p=>{const c=Math.cos(a),q=Math.sin(a);return[C.dp[0]+p[0]*c-p[1]*q,C.dp[1]+p[0]*q+p[1]*c]};
  const K=[[-19,-62],[-15,-66],[15,-66],[19,-62],[19,-27],[3,-10],[-3,-10],[-19,-27]].map(R);const sh=mesh({blend:'mix',lit:false,col:[0,0,0]});solidShadow(sh,K.map(p=>[p[0]+2,p[1]+4]),-5,.3,-2);solidShadow(sh,K.map(p=>[p[0]+2,p[1]+4]),-1,.35,-2);r.draw(sh);
  const m=mesh({tex:gB,col:btn,sp:.1,gl:9});solid(m,K,[[0,-3,.55],[0,8+dn,.85],[1.5,11+dn,1.12],[5,12.5+dn,1]],uv*1.3,D,0);r.draw(m);
  const t=mesh({tex:arrow,col:[255,255,255],blend:'mix',lit:false});const i=t.v.length;[[-9,-56],[9,-56],[9,-38],[-9,-38]].map(R).forEach((p,j)=>t.v.push({p:[...p,13+dn],n:[0,0,1],uv:[[0,0],[1,0],[1,1],[0,1]][j]}));t.t.push(i,i+2,i+1,i,i+3,i+2);r.draw(t)}
 // face buttons
 const fr=30,sym=(k,col)=>canvasTex(ps1?32:64,ps1?32:64,(g,q)=>{g.scale(q/64,q/64);g.strokeStyle=col;g.lineWidth=ps1?6:4.6;g.lineJoin='miter';g.beginPath();if(k=='t'){g.moveTo(32,12);g.lineTo(53,48);g.lineTo(11,48);g.closePath()}if(k=='o')g.arc(32,32,19,0,7);if(k=='x'){g.moveTo(15,15);g.lineTo(49,49);g.moveTo(49,15);g.lineTo(15,49)}if(k=='s')g.rect(15,15,34,34);g.stroke()});
 for(const[k,dx,dy,col]of[['t',0,-46,'#58b79a'],['o',46,0,'#cf6a68'],['x',0,46,'#8399cf'],['s',-46,0,'#c58bb4']]){const x=C.fb[0]+dx,y=C.fb[1]+dy,dn=o.down?.includes(k)?-7:0;blob(x,y,26,-2,.5,2,5);
  const m=mesh({tex:gB,col:btn,sp:.13,gl:16,cull:false});lathe(m,x,y,[[25,-3,.5],[25,8+dn,.85],[23.6,11+dn,1.1],[20,12.8+dn,1.05],[10,13.8+dn,1],[0,14+dn,1]],hi,uv*1.3);r.draw(m);const t=mesh({tex:sym(k,col),blend:'mix',col:[235,235,235],near:false,bias:.004});quad(t,x-15,y-15,30,30,14.6+dn);r.draw(t)}
 // sticks: rubber cap with a dish and a rim
 for(const[c,t]of[[C.ls,o.tl||[0,0]],[C.rs,o.tr||[0,0]]]){const x=c[0]+t[0]*14,y=c[1]+t[1]*14;const neck=mesh({col:stick.map(v=>v*.6),cull:false});lathe(neck,c[0]+t[0]*5,c[1]+t[1]*5,[[24,-20,.4],[16,4,.6]],lo,uv);r.draw(neck);blob(x,y,33,5,.42,4,9);
  const m=mesh({tex:gR,col:stick,sp:.12,gl:7,cull:false});lathe(m,x,y,[[24,8,.4],[33,14,.6],[36,20,.85],[35.5,25,1.05],[32,28,1.22],[28,27.4,1.08],[22,24.5,.86],[12,23,.94],[0,22.6,1]],hi,uv*1.8);m.v.forEach(v=>{v.p[0]+=t[0]*(v.p[2]-14)*.35;v.p[1]+=t[1]*(v.p[2]-14)*.35});r.draw(m)}
 // shoulders
 for(const[k,x,y,W2,H2]of o.sh){const dn=o.down?.includes(k)?-6:0,q=8,K=[[x+q,y],[x+W2-q,y],[x+W2-2,y+2],[x+W2,y+q],[x+W2,y+H2-q],[x+W2-2,y+H2-2],[x+W2-q,y+H2],[x+q,y+H2],[x+2,y+H2-2],[x,y+H2-q],[x,y+q],[x+2,y+2]];
  const sh=mesh({blend:'mix',lit:false,col:[0,0,0]});solidShadow(sh,K.map(p=>[p[0]+2,p[1]+5]),-5,.25,3.4);solidShadow(sh,K.map(p=>[p[0]+2,p[1]+4]),-1,.35,3.4);r.draw(sh);
  const m=mesh({tex:gB,col:dark?btn:[104,104,108],sp:.12,gl:12});solid(m,K,[[0,2,.6],[0,12+dn,.85],[2,16+dn,1.12],[7,18+dn,1]],uv*1.3,D,ps1?0:18);r.draw(m);
  const t=mesh({tex:word(k,dark?'#a9abb2':'#d8d8dc',26,ps1),blend:'mix',bias:.004});quad(t,x+W2/2-20,y+H2/2-10,40,20,18.6+dn);r.draw(t)}
 // select, start, light
 const B=C.mid,small=(K,k)=>{const dn=o.down?.includes(k)?-3:0;const sh=mesh({blend:'mix',lit:false,col:[0,0,0]});solidShadow(sh,K.map(p=>[p[0]+1,p[1]+3]),-2,.4,3.4);r.draw(sh);const m=mesh({tex:gR,col:btn,sp:.08,gl:9});solid(m,K,[[0,2,.6],[0,6+dn,.9],[1.5,8+dn,1.1],[4,8.6+dn,1]],uv*1.6,D,0);r.draw(m)};
 small([[B[0]-44,B[1]-7],[B[0]-12,B[1]-7],[B[0]-9,B[1]-4],[B[0]-9,B[1]+7],[B[0]-12,B[1]+10],[B[0]-44,B[1]+10],[B[0]-47,B[1]+7],[B[0]-47,B[1]-4]],'se');small([[B[0]+12,B[1]-9],[B[0]+15,B[1]-10],[B[0]+42,B[1]+.5],[B[0]+42,B[1]+3],[B[0]+15,B[1]+13],[B[0]+12,B[1]+12]],'st');
 const ink=dark?'#9fa1a8':'#55565a';for(const[t,x]of[['SELECT',-28],['START',27]]){const m=mesh({tex:word(t,ink,17,ps1),blend:'mix',bias:.003});quad(m,B[0]+x-32,B[1]-31,64,18,3.4);r.draw(m)}
 const led=mesh({col:[226,52,44],lit:false});solid(led,[[B[0]-11,B[1]+34],[B[0]+11,B[1]+34],[B[0]+11,B[1]+39],[B[0]-11,B[1]+39]],[[0,2,.6],[1,5,1]],uv,D);r.draw(led);const gl=mesh({blend:'add',lit:false,col:[120,16,10],cull:false});lathe(gl,B[0],B[1]+36.5,[[22,4],[0,4]],12,1);gl.v.forEach(v=>v.a=Math.hypot(v.p[0]-B[0],v.p[1]-B[1]-36.5)>15?0:.7);r.draw(gl);
 const mn=mesh({tex:word('MENU',ink,17,ps1),blend:'mix',bias:.003});quad(mn,B[0]-32,B[1]+46,64,18,3.4);r.draw(mn);
 return r;
 function solidShadow(m,P,d,a,z=-45.5){const c=P.reduce((s,p)=>[s[0]+p[0]/P.length,s[1]+p[1]/P.length],[0,0]);let A=0;for(let i=0;i<P.length;i++){const q=P[(i+1)%P.length];A+=P[i][0]*q[1]-P[i][1]*q[0]}const Q=A<0?[...P].reverse():P;solid(m,Q,[[d-1,z],[d,z]],1,D);for(const v of m.v)if(v.done==null){v.a=a;v.done=1}m.cull=false}
}
const arrow=canvasTex(32,32,g=>{g.fillStyle='#0008';g.beginPath();g.moveTo(16,7);g.lineTo(26,24);g.lineTo(6,24);g.fill();g.fillStyle='#ffffff2a';g.fillRect(6,24,20,2)});
const word=(t,c,px,ps1)=>canvasTex(ps1?64:128,ps1?Math.round(64*(t.length>2?18/64:.5)):Math.round(128*(t.length>2?18/64:.5)),(g,w,h)=>{g.scale(w/128,w/128);g.fillStyle=c;g.font=`700 ${t.length>2?(t.length>4?21:22):40}px "Liberation Sans",Arial`;g.textAlign='center';g.textBaseline='middle';g.fillText(t,64,h/(w/128)/2+2)});
