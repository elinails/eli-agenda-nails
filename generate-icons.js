// GADU Turnos — genera favicons e iconos PWA desde "favicon web.png".
// El archivo fuente es un wordmark GADU con fondo transparente (1000x1000).
// Salida: canvas cuadrado exacto, fondo marfil (#F7F4EE), logo centrado.
//
// Uso: node generate-icons.js
const fs = require('fs');
const path = require('path');
const sharp = require('sharp');

const ROOT = __dirname;
const SRC = path.join(ROOT, 'favicon web.png');
const BG = { r: 247, g: 244, b: 238, alpha: 1 };
const BG_HEX = '#F7F4EE';

const ICONS = [
    { name: 'favicon-16.png', size: 16, content: 0.92 },
    { name: 'favicon-32.png', size: 32, content: 0.92 },
    { name: 'apple-touch-icon.png', size: 180, content: 0.86 },
    { name: 'icon-192.png', size: 192, content: 0.86 },
    { name: 'icon-512.png', size: 512, content: 0.86 },
    { name: 'icon-maskable-512.png', size: 512, content: 0.72 }
];

async function main() {
    if (!fs.existsSync(SRC)) {
        console.error('ERROR: no existe "favicon web.png".');
        process.exit(1);
    }

    // Recorta el aire transparente del wordmark para aprovechar el canvas.
    const trimmed = await sharp(SRC)
        .ensureAlpha()
        .trim({ threshold: 10 })
        .png()
        .toBuffer();

    const meta = await sharp(trimmed).metadata();
    console.log(`Fuente: ${meta.width}x${meta.height} (recortada)`);

    for (const icon of ICONS) {
        const target = Math.max(4, Math.round(icon.size * icon.content));
        const logo = await sharp(trimmed)
            .resize(target, target, {
                fit: 'contain',
                background: { r: 0, g: 0, b: 0, alpha: 0 }
            })
            .png()
            .toBuffer();

        const logoMeta = await sharp(logo).metadata();
        const left = Math.round((icon.size - logoMeta.width) / 2);
        const top = Math.round((icon.size - logoMeta.height) / 2);

        await sharp({
            create: {
                width: icon.size,
                height: icon.size,
                channels: 4,
                background: BG
            }
        })
            .composite([{ input: logo, left, top }])
            .png({ compressionLevel: 9 })
            .toFile(path.join(ROOT, icon.name));

        const out = await sharp(path.join(ROOT, icon.name)).metadata();
        console.log(`✓ ${icon.name}: ${out.width}x${out.height} (fondo ${BG_HEX})`);
    }
}

main().catch((error) => {
    console.error('ERROR generando iconos:', error.message);
    process.exit(1);
});
