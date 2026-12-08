// GADU Turnos — Service Worker
// Red primero; cache como respaldo. Precarga el shell para que la app abra
// sin conexión y para no devolver nunca "undefined" en respondWith (iOS muestra
// "no se puede abrir la página" en ese caso).
// GADU v18: logo claro/oscuro en el shell para que el login no quede con
// imágenes rotas sin conexión. Subir esta constante cada vez que cambie el shell.
const CACHE = 'gadu-turnos-v18';
const SHELL = [
    './',
    'index.html',
    'reservar.html',
    'styles.css',
    'logo azul gadu para fondo blanco.png',
    'logo blanco gadu para fondo oscuro.png',
    'icon-192.png',
    'icon-512.png',
    'apple-touch-icon.png',
    'favicon-32.png',
    'favicon-16.png'
];

// Manifest y estilos estáticos se sirven siempre frescos (no cacheados)
const EXCLUDE_FROM_CACHE = ['manifest.json'];

// I50: permite que la pagina pida activar la version nueva
self.addEventListener('message', function (evento) {
    if (evento.data && evento.data.tipo === 'SKIP_WAITING') self.skipWaiting();
});

self.addEventListener('install', function(evento) {
    // I53: activar la version nueva de inmediato. Antes habia que tocar el
    // banner "Recargar"; si la usuaria lo ignoraba, seguia con el HTML viejo.
    self.skipWaiting();
    evento.waitUntil(
        caches.open(CACHE).then(function(cache) {
            return Promise.all(SHELL.map(function(ruta) {
                return cache.add(new Request(ruta, { cache: 'reload' })).catch(function() { /* seguimos */ });
            }));
        })
    );
});

self.addEventListener('activate', function(evento) {
    evento.waitUntil(
        caches.keys().then(function(claves) {
            return Promise.all(claves.map(function(clave) {
                if (clave !== CACHE) return caches.delete(clave);
            }));
        }).then(function() { return self.clients.claim(); })
    );
});

self.addEventListener('fetch', function(evento) {
    const peticion = evento.request;
    if (peticion.method !== 'GET') return;
    if (peticion.url.indexOf(self.location.origin) !== 0) return;

    // No cachear manifest ni otros archivos en EXCLUDE_FROM_CACHE
    const url = new URL(peticion.url);
    if (EXCLUDE_FROM_CACHE.some(function(path) { return url.pathname.endsWith(path); })) {
        return fetch(peticion, { cache: 'no-store' });
    }

    const opciones = peticion.mode === 'navigate' ? { cache: 'no-store' } : undefined;
    evento.respondWith(
        fetch(peticion, opciones).then(function(respuesta) {
            if (respuesta && respuesta.ok) {
                const copia = respuesta.clone();
                caches.open(CACHE).then(function(cache) {
                    cache.put(peticion, copia).catch(function() {});
                });
            }
            return respuesta;
        }).catch(function() {
            return caches.match(peticion).then(function(cacheada) {
                if (cacheada) return cacheada;
                if (peticion.mode === 'navigate') {
                    return caches.match('./').then(function(shell) {
                        if (shell) return shell;
                        return new Response(
                            '<!doctype html><meta charset="utf-8"><title>Sin conexión</title>' +
                            '<body style="font-family:system-ui;padding:2rem;text-align:center">' +
                            '<h1>Sin conexión</h1><p>Abrí la app con internet al menos una vez.</p></body>',
                            { headers: { 'Content-Type': 'text/html; charset=utf-8' } }
                        );
                    });
                }
                return Response.error();
            });
        })
    );
});