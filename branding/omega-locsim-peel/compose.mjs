// Builds two editable Icon Composer documents with identical map geometry.
// Run from this directory with node compose.mjs <empty output directory>.
import {mkdirSync, writeFileSync, existsSync} from 'node:fs'
import {join} from 'node:path'
const root = process.argv[2]
if (!root || existsSync(join(root, 'OmegaLocSimPeel.icon'))) throw Error('Choose a new output directory')
const color = hex => 'extended-srgb:' + hex.match(/../g).map(n => (parseInt(n,16)/255).toFixed(5)).join(',')+',1.00000'
const paint = c => Array.isArray(c) ? {'linear-gradient': c.map(color)} : {solid:color(c)}
const fills = (light, dark = light) => ({'fill-specializations': [{value:paint(light)}, {appearance:'dark',value:paint(dark)}]})
const path = d => '<path d="'+d+'" fill="white"/>'
const line = (d,w) => '<path d="'+d+'" stroke="white" stroke-width="'+w+'" stroke-linecap="round" stroke-linejoin="round" fill="none"/>'
const disc = r => '<circle cx="307" cy="316" r="'+r+'" fill="white"/>'
const seam = 'M0 676C201 664 369 575 501 460C679 316 802 161 848 0'
const mask = 'M0 0H848C802 161 679 316 501 460C369 575 201 664 0 676Z'
const rolled = 'C882 198 723 380 567 520C407 658 196 722 0 676Z'
const omega = 'M166 756H304C236 691 192 611 192 510A320 320 0 1 1 832 510C832 611 788 691 720 756H858Q868 756 868 766V824Q868 834 858 834H600Q590 834 590 824V736C590 729 594 724 602 721C683 688 738 607 738 510A226 226 0 1 0 286 510C286 607 341 688 422 721C430 724 434 729 434 736V824Q434 834 424 834H166Q156 834 156 824V766Q156 756 166 756Z'
for(const peeled of [false,true]){
 const dir=join(root,peeled?'OmegaLocSimPeel.icon':'CompleteMap.icon')
 mkdirSync(join(dir,'Assets'),{recursive:true})
 const groups=[]
 let layers, clip
 function group(name,opacity,depth,masked=false,glass=false) {
   clip=masked&&peeled
   layers=[]
   groups.push({name,layers,shadow:{kind:'neutral',opacity},translucency:{enabled:depth>0,value:depth},refractivity:{enabled:glass,depth:0.12,strength:0.16}})
 }
 function layer(name,shape,light,dark=light,opacity=1,glass=true) {
   const file=name.replaceAll(' ','-')+'.svg'
   if(clip)shape='<defs><clipPath id="peel">'+path(mask)+'</clipPath></defs><g clip-path="url(#peel)">'+shape+'</g>'
   writeFileSync(join(dir,'Assets',file),'<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024">'+shape+'</svg>\n')
   layers.push({name, 'image-name':file, ...fills(light,dark), opacity, glass})
 }
 if(peeled){
   group('Curled edge',0.94,0.02,false,true)
   layer('Peel lip',line(seam,7),'ffffff','f0f5ff')
   layer('Fold reflection',path(seam+'C825 185 691 345 523 484C368 614 175 692 0 676Z'),['e1eaf6','ffffff'],['454f68','dde8fd'],0.84)
   layer('Rolled highlight',path('M0 676C163 692 377 644 533 496C707 350 837 180 848 0C846 183 714 366 543 507C387 654 170 701 0 676Z'),'ffffff','dce6ff',0.36)
   layer('Peel underside',path(seam+rolled),['7995bd','edf8ff'],['282e3d','a2b6d2'])
 }
 group('Navigation lens',0.7,0.045,true,true)
 layer('Navigation arrow',path('M288 213Q293 199 307 199Q321 199 326 213L398 398C405 417 390 429 376 416L315 360Q307 352 299 360L238 416C224 429 209 417 216 398Z'),'ffffff')
 layer('Navigation lens',disc(178),['0097ff','006aff'],['0097ff','006aff'])
 layer('Blue rim reflection',line('M239 130Q308 102 376 130',28),'29a3ff','26aeff',0.78)
 layer('Pink rim reflection',line('M138 420A199 199 0 0 1 111 292',28),'ff7ab8','575661',0.68)
 layer('Green rim reflection',line('M451 180Q489 220 499 270',24),'63d784','62616e',0.8)
 layer('Navigation rim',disc(222),['ffffff','eef6ff'],['bcc8de','67697a'])
 group('Map sheet',0.12,0.015,true)
 layer('Interchange outer lane',line('M662 -20A362 362 0 0 0 1044 362',6),'ffffff','d6dfeb')
 layer('Interchange inner lane',line('M709 -20A315 315 0 0 0 1044 315',6),'ffffff','d6dfeb')
 layer('Corner interchange',line('M685 -20A339 339 0 0 0 1044 339',122),'70dc81','3a3d4d')
 layer('Lower vertical road',path('M166 398H448V1024H166Z'),'e4e6e9','242432')
 layer('Route corridor',path('M205 0H409V440H205Z'),['02aeff','007aff'])
 layer('Diagonal road',path('M-80 45L1104 756L1104 992L-80 281Z'),'f7f8fb','363742')
 layer('Gold district',path('M448 546L1024 896V1024H448Z'),'ffbe09','0f1018')
 layer('Pink district',path('M0 328L166 427V1024H0Z'),['ff74b8','ed4291'],'0c0e18')
 layer('West park',path('M0 0H166V146Q166 196 126 171L0 88Z'),'37da62','111521')
 layer('East park',path('M448 0H1024V1024H448Z'),['38df58','29bd54'],['161825','080910'])
 layer('Map foundation',path('M0 0H1024V1024H0Z'),'ffffff','474a55')
 if(peeled){
   group('Omega engineering drawing',0,0)
   layer('Omega outline',line(omega,19),'ffffff')
   layer('Omega frost',path(omega),'a8e3ff','a8e3ff',0.42,false)
   const guide=(name,shape,alpha)=>layer(name,shape,'dcf6ff','dcf6ff',alpha,false)
   for(const r of [226,356])guide('Construction circle '+r,'<circle cx="512" cy="510" r="'+r+'" fill="none" stroke="white" stroke-width="3.5"/>',0.55)
   guide('Ascending diagonal',line('M0 1024L1024 0',3),0.36)
   guide('Descending diagonal',line('M0 0L1024 1024',3),0.36)
   for(let n=128;n<1024;n+=128){
     guide('Grid horizontal '+n,line('M0 '+n+'H1024',n===512?4:3),0.53)
     guide('Grid vertical '+n,line('M'+n+' 0V1024',n===512?4:3),0.53)
   }
 }
 const doc={...fills(peeled?['0097ff','0046cc']:'ffffff'),groups,'supported-platforms':{squares:['iOS']}}
 writeFileSync(join(dir,'icon.json'),JSON.stringify(doc,null,2)+'\n')
}
