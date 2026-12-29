const CACHE='satco-gamay-pwa-v4-monitoring';
const SHELL=['./','./index.html','./manifest.json','./icons/satco-192.png','./icons/satco-512.png'];
self.addEventListener('install',event=>{event.waitUntil(caches.open(CACHE).then(cache=>cache.addAll(SHELL)));self.skipWaiting()});
self.addEventListener('activate',event=>{event.waitUntil(caches.keys().then(keys=>Promise.all(keys.filter(k=>k.startsWith('satco-gamay-pwa-')&&k!==CACHE).map(k=>caches.delete(k)))));self.clients.claim()});
self.addEventListener('fetch',event=>{
 if(event.request.method!=='GET')return;
 const url=new URL(event.request.url);
 if(url.origin!==self.location.origin)return;
 // Staff and administration pages are network-only; no passenger-page fallback or cached staff response.
 if(url.pathname.includes('/monitoring/')||url.searchParams.get('staff')==='admin'){
  event.respondWith(fetch(event.request).catch(()=>new Response('SATCO staff access requires an internet connection.',{status:503,headers:{'Content-Type':'text/plain; charset=utf-8'}})));return;
 }
 if(event.request.mode==='navigate'){event.respondWith(fetch(event.request).catch(()=>caches.match('./index.html')));return;}
 event.respondWith(caches.match(event.request).then(cached=>cached||fetch(event.request).then(response=>{if(response.ok){const copy=response.clone();caches.open(CACHE).then(cache=>cache.put(event.request,copy));}return response;})));
});
