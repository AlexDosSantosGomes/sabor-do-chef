self.addEventListener('install',()=>self.skipWaiting());
self.addEventListener('activate',event=>event.waitUntil(self.clients.claim()));

// Navegações do cardápio sempre consultam a versão publicada, evitando HTML antigo
// retido no cache HTTP do navegador. Não armazenamos respostas nem fazemos polling.
self.addEventListener('fetch',event=>{
 const request=event.request;
 if(request.method!=='GET'||request.mode!=='navigate')return;
 const url=new URL(request.url);
 if(url.origin!==self.location.origin)return;
 event.respondWith(
  fetch(request,{cache:'no-store'}).catch(()=>fetch(request))
 );
});

self.addEventListener('push',event=>{let d={};try{d=event.data?event.data.json():{}}catch{}event.waitUntil(self.registration.showNotification(d.title||'Sabor do Chef',{body:d.body||'Seu pedido teve uma atualização.',data:{url:'./cardapio-com-logo-atualizado.html'}}));});
self.addEventListener('notificationclick',event=>{event.notification.close();event.waitUntil(clients.matchAll({type:'window',includeUncontrolled:true}).then(a=>{for(const c of a){if('focus'in c)return c.focus();}return clients.openWindow('./cardapio-com-logo-atualizado.html');}));});