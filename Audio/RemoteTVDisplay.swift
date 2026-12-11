import Foundation

/// A dedicated, read-only TV companion screen served by the iPad's existing
/// local-network remote server. Audio continues through the selected AirPlay
/// route; this page only renders artwork, metadata and synchronized lyrics.
enum RemoteTVDisplay {
    static let html = #"""
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
<meta name="theme-color" content="#08090b">
<title>Toyako TV</title>
<style>
:root{color-scheme:dark;font-family:-apple-system,BlinkMacSystemFont,"SF Pro Display",system-ui,sans-serif}
*{box-sizing:border-box}
html,body{margin:0;width:100%;height:100%;overflow:hidden;background:#08090b;color:#fff}
body{position:relative}
#backdrop{position:fixed;inset:-5%;width:110%;height:110%;object-fit:cover;filter:blur(70px) brightness(.30) saturate(1.25);opacity:0;transition:opacity 1s}
#backdrop.visible{opacity:.72}
.shade{position:fixed;inset:0;background:linear-gradient(90deg,rgba(0,0,0,.36),rgba(0,0,0,.74)),linear-gradient(0deg,rgba(0,0,0,.6),transparent 42%,rgba(0,0,0,.18))}
main{position:relative;z-index:1;width:100%;height:100%;display:grid;grid-template-columns:minmax(300px,.78fr) minmax(0,1.22fr);gap:clamp(36px,5vw,88px);align-items:center;padding:6vh 7vw}
.left{min-width:0;display:flex;flex-direction:column;align-items:flex-start}
.art{width:min(38vw,66vh);aspect-ratio:1;object-fit:cover;border-radius:clamp(14px,1.5vw,26px);box-shadow:0 28px 100px #0009;background:#ffffff12}
.info{margin-top:clamp(22px,3vh,38px);width:100%;min-width:0}
.title{font-size:clamp(28px,3vw,54px);font-weight:760;letter-spacing:-.04em;line-height:1.08;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
.artist{font-size:clamp(18px,1.8vw,30px);color:#ffffffad;margin-top:10px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
.album{font-size:clamp(14px,1.2vw,20px);color:#ffffff72;margin-top:6px}
.progress{margin-top:clamp(24px,4vh,46px);width:100%;height:5px;background:#ffffff35;border-radius:9px;overflow:hidden}
.progress>i{display:block;height:100%;width:0;background:#fff;border-radius:9px;transition:width .2s linear}
.times{display:flex;justify-content:space-between;color:#ffffff8a;font-size:clamp(12px,1vw,16px);font-variant-numeric:tabular-nums;margin-top:9px}
.right{height:86%;min-height:0;display:flex;align-items:center;overflow:hidden;mask-image:linear-gradient(transparent,#000 12%,#000 88%,transparent)}
#lyrics{width:100%;max-height:100%;overflow:hidden;display:flex;flex-direction:column;justify-content:center;gap:clamp(18px,3vh,38px)}
.line{font-size:clamp(27px,3.25vw,58px);font-weight:720;line-height:1.16;letter-spacing:-.035em;color:#fff;opacity:.2;filter:blur(1.2px);transform:scale(.985);transform-origin:left center;transition:opacity .35s,filter .35s,transform .35s}
.line.past{opacity:.12;filter:blur(2px)}
.line.active{opacity:1;filter:none;transform:scale(1)}
.word{transition:color .12s,text-shadow .12s}
.word.done{color:#fff}
.word.current{color:#fff;text-shadow:0 0 24px #fff9}
.word.upcoming{color:#ffffffa0}
.roman{font-size:.42em;font-weight:500;letter-spacing:0;color:#ffffff9c;margin-top:9px}
.empty{font-size:clamp(24px,2.4vw,42px);font-weight:650;color:#ffffff8a}
.brand{position:fixed;z-index:2;top:3.5vh;left:4vw;color:#ffffff66;font-size:13px;font-weight:750;letter-spacing:.22em;text-transform:uppercase}
@media(max-aspect-ratio:1/1){main{grid-template-columns:1fr;grid-template-rows:auto 1fr;gap:3vh;padding:7vh 7vw 5vh}.left{display:grid;grid-template-columns:minmax(120px,28vw) 1fr;column-gap:5vw;align-items:center}.art{width:100%}.info{margin:0}.title{font-size:clamp(22px,5vw,38px)}.artist{font-size:clamp(15px,3.5vw,24px)}.album{font-size:14px}.progress,.times{grid-column:1/-1}.progress{margin-top:3vh}.right{height:100%}.line{font-size:clamp(24px,5vw,42px)}}
</style>
</head>
<body>
<img id="backdrop" alt=""><div class="shade"></div><div class="brand">TOYAKO</div>
<main>
<section class="left">
<img class="art" id="art" alt="Album artwork">
<div class="info"><div class="title" id="title">Waiting for music</div><div class="artist" id="artist"></div><div class="album" id="album"></div></div>
<div class="progress"><i id="bar"></i></div><div class="times"><span id="elapsed">0:00</span><span id="remaining">0:00</span></div>
</section>
<section class="right"><div id="lyrics"><div class="empty">Your music, on the big screen.</div></div></section>
</main>
<script>
let state=null,position=0,lastTick=Date.now(),trackID='',lyricSignature='';
const $=id=>document.getElementById(id);
const fmt=n=>{n=Math.max(0,Math.floor(n||0));return Math.floor(n/60)+':'+String(n%60).padStart(2,'0')};
async function getState(){const response=await fetch('/api/state',{cache:'no-store'});if(!response.ok)throw Error('Unable to connect to Toyako');return response.json()}
function safe(s){return String(s??'').replace(/[&<>'"]/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;',"'":'&#39;','"':'&quot;'}[c]))}
function signatureOf(lines){return lines.map(line=>String(line.time)+':'+line.text+':'+(line.words||[]).length).join('|')}
function makeLyricContent(lines,settings){
 const box=$('lyrics');box.replaceChildren();
 if(!lines.length){const empty=document.createElement('div');empty.className='empty';empty.textContent='Lyrics unavailable';box.append(empty);return}
 for(const line of lines){
  const el=document.createElement('div');el.className='line';el.dataset.time=line.time;
  const text=document.createElement('div');
  if(Array.isArray(line.words)&&line.words.length){
   for(const word of line.words){
    const units=Array.isArray(word.units)&&word.units.length?word.units:[word];
    for(const unit of units){const span=document.createElement('span');span.className='word';span.dataset.start=unit.startTime;span.dataset.end=unit.endTime;span.textContent=unit.text||'';text.append(span)}
   }
  }else{text.textContent=line.text||''}
  el.append(text);
  if(settings?.['Toyako.Lyrics.ShowRomanization']&&line.romanized){const roman=document.createElement('div');roman.className='roman';roman.textContent=line.romanized;el.append(roman)}
  box.append(el);
 }
}
function render(){
 if(!state?.available)return;
 const track=state.track||{};
 $('title').textContent=track.title||'Nothing Playing';$('artist').textContent=track.artist||'';$('album').textContent=track.album||'';
 $('elapsed').textContent=fmt(position);$('remaining').textContent='-'+fmt(Math.max(0,(state.duration||0)-position));
 $('bar').style.width=(state.duration>0?Math.min(100,position/state.duration*100):0)+'%';
 const artURL=track.artworkURL?track.artworkURL+'?track='+encodeURIComponent(track.id):'';
 if(artURL){if($('art').getAttribute('src')!==artURL)$('art').src=artURL;if($('backdrop').getAttribute('src')!==artURL)$('backdrop').src=artURL;$('backdrop').classList.add('visible')}else{$('art').removeAttribute('src');$('backdrop').removeAttribute('src');$('backdrop').classList.remove('visible')}
 const lyrics=state.lyrics||[],sig=signatureOf(lyrics);
 if(sig!==lyricSignature||trackID!==track.id){makeLyricContent(lyrics,state.settings||{});lyricSignature=sig;trackID=track.id}
 const rows=[...$('lyrics').querySelectorAll('.line')];
 let active=-1;rows.forEach((row,i)=>{const start=Number(row.dataset.time)||0;if(start<=position)active=i});
 rows.forEach((row,i)=>{
  row.classList.toggle('active',i===active);row.classList.toggle('past',i<active);
  row.querySelectorAll('.word').forEach(word=>{
   const start=Number(word.dataset.start)||0,end=Number(word.dataset.end)||start;
   word.classList.toggle('done',position>=end);word.classList.toggle('current',position>=start&&position<end);word.classList.toggle('upcoming',position<start);
  });
 });
}
async function refresh(){try{const next=await getState();const now=Date.now();position=next.position||0;state=next;lastTick=now;render()}catch(error){$('title').textContent='Connect to Toyako';$('artist').textContent='Keep Toyako open on your iPad and connect both devices to the same Wi-Fi network.'}}
setInterval(()=>{if(state?.playing){position=Math.min(state.duration||Infinity,position+(Date.now()-lastTick)/1000);lastTick=Date.now();render()}},100);
setInterval(refresh,500);refresh();
</script>
</body></html>
"""#
}
