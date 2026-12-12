# GADU Turnos

**Agenda y reservas online** para estéticas, peluquerías, barberías y servicios de belleza.

🌐 **Producción:** https://gaduturnos.vercel.app

Parte del ecosistema **GADU**, junto con **[GADU Control](https://gaducontrol.vercel.app)**:
Control administra el negocio, el catálogo, los cobros y el plan (freemium / Pro / prueba
de 15 días); Turnos toma ese beneficio para habilitar el **Plan Pro** de la agenda **sin
compartir base ni sesión** entre los dos proyectos.

| Producto | Rol principal | Dominio |
|---|---|---|
| **GADU Control** | Negocio, catálogo/landing, cobros, plan y **entitlement** | https://gaducontrol.vercel.app |
| **GADU Turnos** | Agenda, reservas, staff y disponibilidad; **consume** el Pro | https://gaduturnos.vercel.app |

---

## Qué resuelve

GADU Turnos digitaliza la gestión de turnos de locales de belleza y cuidado personal:

- **Clientas** reservan en pocos toques (servicio → profesional → día → hora) sin crear cuenta: solo nombre y WhatsApp.
- **Profesionales** configuran su disponibilidad real en el **tornero** (días y franjas); la reserva solo ofrece horarios que existen y están libres.
- **Dueños** ven la agenda, evitan solapamientos, aprueban solicitudes y gestionan staff, clientes y métricas desde el panel.
- **Plan Pro** (multi-staff, landing y catálogo propios) se habilita desde GADU Control y se refleja acá por entitlement.
- **Offline-first** con Service Worker (`sw.js` v24): network-first con respaldo en caché.

---

## Estructura principal

```
gadu-turnos/
├── index.html          # App de la dueña/staff: agenda, equipo, tornero y ajustes (PWA)
├── reservar.html       # Reserva pública en pasos: servicio, profesional, día y hora libres
├── admin.html          # Panel de administración (agenda, clientes, métricas, staff)
├── sw.js               # Service Worker v24 (network-first + fallback offline y precache del shell)
├── manifest.json       # PWA manifest (iconos, nombre, theme-color)
├── styles.css          # Estilos globales compartidos
├── gadu-temas.css      # Sistema de temas (claro/oscuro, paletas por salón)
├── package.json        # Script de tests de contrato (node:test)
├── tests/              # Tests de contrato sobre SQL/HTML (no tocan red ni base)
├── supabase/           # Backend (PostgreSQL + Auth + Edge Functions)
│   ├── functions/      # Edge Functions (Deno)
│   │   ├── sync-gadu-pro/      # Puente con GADU Control: contract v1, caché TTL 10 min y HMAC
│   │   ├── admin-backup-trigger/# Backups programados a GitHub
│   │   ├── impersonate/        # God Mode: ingresar como clienta
│   │   └── admin-user/         # Gestión de usuarios (solo superadmin)
│   ├── sql/            # SQL aplicado a mano en el SQL Editor
│   │   ├── i115_gadu_entitlement_control.sql       # caché + flag + mi_entitlement_control
│   │   ├── i116_gadu_p0_cupo_y_ownership.sql       # cupo por plan efectivo + ownership de solicitudes
│   │   └── i117_gadu_tornero_disponibilidad_real.sql # disponibilidad real por profesional
│   └── seed/           # Datos de prueba (gitignored)
├── _brand/             # Assets de marca
├── _audit/             # Artefactos de auditoría (histórico, trackeado)
├── _qa_shots/          # Capturas de QA visual (gitignored)
└── .github/workflows/  # CI/CD (backups y alertas de seguridad)
```

---

## Puesta en marcha básica

### Requisitos
- Node.js ≥ 20
- Cuenta en [Supabase](https://supabase.com) (proyecto nuevo o existente)
- Cuenta en [Vercel](https://vercel.com) (opcional, para deploy)

### 1. Clonar y configurar el proyecto
```bash
git clone https://github.com/turnos-gadu/gadu-turnos.git
cd gadu-turnos
```

> No hay `.env.example`: la URL y la **publishable key** de Supabase están embebidas en los
> HTML (`index.html`, `reservar.html`, `admin.html`). Los secretos (`service_role`,
> `GADU_INTERNAL_SECRET`) se cargan en **Supabase → Edge Functions → Secrets** y **nunca**
> van al repo ni al frontend.

### 2. Instalar dependencias
```bash
npm ci
# styles.css se versiona compilado; si tocás clases de Tailwind, recompilá con tu toolchain local.
```

### 3. Supabase local (opcional, para desarrollo)
```bash
supabase start
supabase functions serve  # Edge Functions en localhost:54321
```

> El esquema de este proyecto **no** se aplica con `supabase db reset`: el SQL vive en
> `supabase/sql/i*.sql` y se corre a mano en el **SQL Editor** del proyecto real, en orden
> (`i115` → `i116` → `i117` y siguientes).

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
npm test     # tests de contrato: node --test "tests/*.test.js" (no tocan red ni base)
```

> Los scripts de build/lint/preview que aparecían antes ya no están en `package.json`:
> el sitio se sirve estático y `styles.css` va compilado en el repo.

---

## Arquitectura de datos (resumen)

- **Auth:** Supabase Auth (OAuth Google, email/OTP, magic link). MFA opcional para staff.
- **RLS:** Row Level Security en todas las tablas (`clientes`, `turnos`, `servicios`, `miembros_salon`, `salones`, `entitlement_control`, etc.).
- **RPCs** (`SECURITY DEFINER` + `search_path` fijo): reservas (`gadu_reserva_salon`, `gadu_reserva_disponibilidad`, `gadu_reserva_solicitud_v2`), aprobación (`solicitud_aprobar`), plan (`mi_plan_efectivo`, `mi_entitlement_control`) y portal de clienta (`turnos_de_cliente`, `vincular_mi_cuenta`).
- **Disponibilidad:** `profesional_horarios` (día + franjas), `profesional_bloqueos` y `servicio_profesionales`; la reserva pública solo usa lo configurado.
- **Entitlement:** `entitlement_control` (caché por salón) + `gadu_es_pro()` + flag `control_entitlement_habilitado`.
- **Edge Functions:** operaciones sensibles (backups, impersonación, admin users y el puente `sync-gadu-pro`) — `service_role` solo en servidor.
- **PWA:** `sw.js` v24 (network-first; cachea el shell y cae al respaldo offline); `manifest.json` permite "Instalar app".

---

## Puente con GADU Control (`i115`)

Control es la **fuente de verdad** del plan: emite un entitlement versionado (`version: 1`)
con `plan` (founder / premium / pro / freemium), `pro`, `trial`, `source`, `valid_until`,
`trial_hasta` y `features.turnos_pro`. Turnos **solo lo consume**: no cambia planes, no
cobra y no comparte base ni sesión.

**Cómo viaja el beneficio:**

1. Control expone `POST /api/gadu/entitlement-turnos`, autenticado servidor a servidor con
   `x-gadu-secret` + `x-gadu-timestamp` + `x-gadu-signature` (HMAC-SHA256), y resuelve el
   **email verificado** contra su `auth.users`. Nunca se confía en `?origen=turnos` ni en
   emails por query string.
2. La Edge Function **`sync-gadu-pro` v2** corre una vez por sesión de la dueña, consulta ese
   endpoint y **escribe la caché** con `service_role`.
3. La app lee `mi_entitlement_control()` y `gadu_es_pro()` suma el Pro de Control al plan
   local (nunca lo reemplaza ni lo degrada).

- **Caché:** `public.entitlement_control` (una fila por salón, **TTL 10 min**). Si Control
  no responde, se mantiene la última caché y no se inventa un freemium.
- **Feature flag:** `configuracion_global.control_entitlement_habilitado` (default
  `false`). Apagado, el comportamiento es el de siempre; se enciende con un `update`, sin deploy.
- **Sin escrituras de plan:** `sync-gadu-pro` v2 ya **no** toca `salones.plan_id` ni
  `suscripciones`; por eso una revocación de Control vence sola por `valid_until`.
- **SQL:** [`i115`](supabase/sql/i115_gadu_entitlement_control.sql) (tabla + flag +
  `mi_entitlement_control` + `gadu_es_pro`).
- **Secrets (solo Edge Functions):** `GADU_CONTROL_ENTITLEMENT_URL`
  (`https://gaducontrol.vercel.app/api/gadu/entitlement-turnos`) + `GADU_INTERNAL_SECRET`
  (mismo valor que en Control, ≥ 24 caracteres).

---

## Tornero, cupo y disponibilidad real (`i116`–`i117`)

- **Tornero (`index.html`):** cada profesional define días y franjas en
  `profesional_horarios` (con presets rápidos) y sus bloqueos puntuales en
  `profesional_bloqueos`. La reserva pública solo ofrece esos tramos.
- **Disponibilidad (`i117`):** `gadu_reserva_disponibilidad()` devuelve los slots libres y
  dos claves aditivas, `configurado` y `cerrado`. El fallback 09:00–20:00 queda **solo** para
  profesionales que nunca cargaron horarios; un día sin tramo activo se considera cerrado.
- **Reserva rápida (`reservar.html`):** 5 pasos con chips y auto-selección de servicio,
  profesional, primer día con cupo y primera hora libre; solo pide nombre y WhatsApp.
- **Cupo y ownership (`i116`):** el cupo de `miembros_salon` se calcula por **plan efectivo**
  (incluye Pro de Control); al aprobar una solicitud, la ficha y el turno quedan a nombre de
  la clienta o `NULL` (nunca del aprobador) y se vinculan después por teléfono.

> Orden de aplicación en el SQL Editor: **i115 → i116 → i117** (idempotentes; no destructivas).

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