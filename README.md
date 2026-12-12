# GADU Turnos

**Agenda y reservas online** para estéticas, peluquerías, barberías y servicios de belleza.

🌐 **Producción:** https://gaduturnos.vercel.app

---

## Qué resuelve

GADU Turnos digitaliza la gestión de turnos de locales de belleza y cuidado personal:

- **Clientas** reservan 24/7 desde el celular sin llamar ni escribir.
- **Profesionales** ven su agenda en tiempo real, evitan solapamientos y confirman/cancelan con un clic.
- **Dueños** acceden a métricas de ocupación, historial, exportaciones y gestión de staff desde un panel admin.
- **Offline-first** gracias al Service Worker: la app funciona aunque la conexión falle momentáneamente.

---

## Estructura principal

```
gadu-turnos/
├── index.html          # Landing / punto de entrada (PWA)
├── reservar.html       # Vista pública de reservas (catálogo, horarios, formulario)
├── admin.html          # Panel de administración (agenda, clientes, métricas, staff)
├── sw.js               # Service Worker (cache, offline, push notifications)
├── manifest.json       # PWA manifest (iconos, nombre, theme-color)
├── styles.css          # Estilos globales compartidos
├── gadu-temas.css      # Sistema de temas (claro/oscuro, paletas por salón)
├── tailwind.config.js  # Configuración de Tailwind CSS
├── tailwind.src.css    # CSS base con directivas @tailwind
├── package.json        # Dependencias de desarrollo (build, lint, test)
├── supabase/           # Backend-as-a-Service (PostgreSQL + Auth + Edge Functions)
│   ├── functions/      # Edge Functions (Deno)
│   │   ├── sync-gadu-pro/      # Sincronía con GADU Control
│   │   ├── admin-backup-trigger/# Backups programados a GitHub
│   │   ├── impersonate/        # God Mode: ingresar como clienta
│   │   └── admin-user/         # Gestión de usuarios (solo superadmin)
│   ├── migrations/     # Esquema SQL (RLS, RPCs, triggers)
│   └── seed/           # Datos de prueba (gitignored)
├── _brand/             # Assets de marca (logos, favicons) — gitignored
├── _audit/             # Artefactos de auditoría local — gitignored
├── _qa_shots/          # Capturas de QA visual — gitignored
└── .github/workflows/  # CI/CD (build, test, deploy a Vercel)
```

---

## Puesta en marcha básica

### Requisitos
- Node.js ≥ 20
- Cuenta en [Supabase](https://supabase.com) (proyecto nuevo o existente)
- Cuenta en [Vercel](https://vercel.com) (opcional, para deploy)

### 1. Clonar y configurar variables de entorno
```bash
git clone https://github.com/turnos-gadu/gadu-turnos.git
cd gadu-turnos
cp .env.example .env.local   # completar con tus claves de Supabase
```

> **Nunca** subas `.env.local` ni archivos de `_audit/` / `_brand/` / `supabase/seed/` al repo (están en `.gitignore`).

### 2. Instalar dependencias y compilar CSS
```bash
npm ci
npm run build:css      # genera styles.css minificado con Tailwind JIT
```

### 3. Levantar Supabase local (opcional, para desarrollo)
```bash
supabase start
supabase db reset      # aplica migraciones + seed de prueba
supabase functions serve  # Edge Functions en localhost:54321
```

### 4. Desarrollo local
```bash
# Opción A: servir estáticos con cualquier servidor (ej. npx serve)
npx serve .

# Opción B: Vercel CLI (replica el entorno de producción)
vercel dev
```

### 5. Deploy a producción (Vercel)
```bash
vercel --prod
# Variables de entorno en Vercel Dashboard → Settings → Environment Variables
```

---

## Variables de entorno requeridas

| Variable | Descripción | Dónde se usa |
|---|---|---|
| `SUPABASE_URL` | URL del proyecto Supabase | Frontend + Edge Functions |
| `SUPABASE_ANON_KEY` / `SUPABASE_PUBLISHABLE_KEY` | Clave pública (anon) | Frontend (`index.html`, `reservar.html`, `admin.html`) |
| `SUPABASE_SERVICE_ROLE_KEY` | **Secreto** — solo Edge Functions | `supabase/functions/*/index.ts` (vía `Deno.env`) |
| `GADU_INTERNAL_SECRET` | Secreto compartido con GADU Control (≥ 24 caracteres) | `sync-gadu-pro` |
| `GADU_CONTROL_ENTITLEMENT_URL` | Endpoint del entitlement de GADU Control (`/api/gadu/entitlement-turnos`). Se acepta el nombre viejo `GADU_CONTROL_PRO_CHECK_URL` | `sync-gadu-pro` |
| `GITHUB_BACKUP_TOKEN` | PAT con `actions:write` | `admin-backup-trigger` |
| `GITHUB_REPO` | `owner/repo` destino del backup | `admin-backup-trigger` |
| `ADMIN_ORIGINS` | Orígenes permitidos para God Mode | `impersonate`, `admin-user` |
| `REQUIRE_AAL2` | `"true"`/`"false"` — exigir 2FA en admin | `impersonate`, `admin-user` |

> Las **claves secretas** (`SERVICE_ROLE_KEY`, `GADU_INTERNAL_SECRET`, `GITHUB_BACKUP_TOKEN`, etc.) **nunca** van en el frontend. Se configuran en:
> - **Supabase Dashboard → Edge Functions → Secrets** (para Edge Functions)
> - **Vercel Dashboard → Environment Variables** (solo las públicas: `SUPABASE_URL`, `ANON_KEY`)

---

## Scripts disponibles (`package.json`)

```bash
npm run build:css      # Compila Tailwind → styles.css (producción)
npm run dev:css        # Watch mode para desarrollo
npm run lint           # ESLint + Prettier + stylelint
npm run test           # Vitest (unitarias) + Playwright (e2e)
npm run preview        # Sirve build local para verificación previa
```

---

## Arquitectura de datos (resumen)

- **Auth:** Supabase Auth (email/OTP, magic link, OAuth Google/Apple). MFA opcional para staff.
- **RLS:** Row Level Security en todas las tablas (`clientes`, `turnos`, `servicios`, `profesionales`, `salones`, `billeteras_puntos`, `movimientos_puntos`, `resenas`).
- **RPCs** (`SECURITY DEFINER` + `search_path` fijo): `turnos_de_cliente`, `obtener_mis_puntos`, `cliente_canjear_puntos`, `crear_resena`, `vincular_mi_cuenta`, etc.
- **Edge Functions:** Operaciones sensibles (backups, impersonación, admin users, sincronía externa) — corren con `service_role` solo en servidor.
- **PWA:** `sw.js` cachea shell + assets; `manifest.json` permite "Instalar app" en iOS/Android.

---

## Puente con GADU Control (`i115`)

Turnos puede tomar el **Plan Pro** que emite GADU Control sin compartir base ni Auth:
la identidad se vincula por el email ya verificado en el JWT de Turnos y un canal
servidor a servidor firmado (secreto + timestamp + HMAC-SHA256).

- **Caché:** `public.entitlement_control` (una fila por salón, **TTL 10 min**). La
  escribe solo la Edge Function `sync-gadu-pro` con `service_role`; la app la lee con
  `mi_entitlement_control()`. Si Control no responde, se mantiene la última caché.
- **Feature flag:** `configuracion_global.control_entitlement_habilitado` (default
  `false`). Apagado, el comportamiento es el de siempre; se enciende con un `update`,
  sin deploy.
- **Nunca degrada:** `gadu_es_pro()` = Pro local **o** Pro de Control vigente. El Pro
  pagado en Turnos y el Fundador siguen mandando.
- **SQL:** [`supabase/sql/i115_gadu_entitlement_control.sql`](supabase/sql/i115_gadu_entitlement_control.sql)
  (idempotente, no destructivo).
- **Secrets (solo Edge Functions):** `GADU_CONTROL_ENTITLEMENT_URL` +
  `GADU_INTERNAL_SECRET` (mismo valor que en Control, ≥ 24 caracteres).

---

## Accesibilidad y calidad

- **WCAG 2.1 AA** como línea base (contraste, foco visible, ARIA en modales/tabs, landmarks).
- **Design tokens** centralizados en `gadu-temas.css` (clamp tipográfico, spacing 4px, OKLCH).
- **Design QA** automatizado: `design_lint` (AI-taste, contraste, tipografía) + `probe_shortlist` (direcciones visuales) + `deck_check/deck_export` (presentaciones).

---

## Licencia

Código propietario — **GADU Turnos** © 2024-2026.  
Uso interno y comercial autorizado para la organización `turnos-gadu`.  
No se permite redistribución ni sublicenciamiento sin consentimiento escrito.

---

## Contacto

- **Producto:** https://gaduturnos.vercel.app
- **Soporte técnico:** abre un *Issue* en este repositorio (solo colaboradores)
- **Equipo:** GADU · turnos-gadu@gadu.com.ar