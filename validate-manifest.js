// GADU Turnos — valida manifest.json y las dimensiones reales de los iconos.
// Uso: node validate-manifest.js
const fs = require('fs');
const path = require('path');
const sharp = require('sharp');

(async () => {
    let ok = true;
    try {
        const data = JSON.parse(fs.readFileSync('manifest.json', 'utf8'));
        console.log('manifest.json: JSON válido');
        console.log('name:', data.name);
        console.log('short_name:', data.short_name);
        console.log('theme_color:', data.theme_color);
        console.log('background_color:', data.background_color);

        for (const icon of data.icons || []) {
            const src = String(icon.src || '').split('?')[0].replace(/^\//, '');
            const file = path.join(process.cwd(), src);
            if (!fs.existsSync(file)) {
                console.error(`✗ Falta ${icon.src}`);
                ok = false;
                continue;
            }
            const meta = await sharp(file).metadata();
            const esperado = String(icon.sizes || '');
            const real = `${meta.width}x${meta.height}`;
            if (esperado !== real) {
                console.error(`✗ ${icon.src}: declarado ${esperado}, real ${real}`);
                ok = false;
            } else {
                console.log(`✓ ${icon.src}: ${real}`);
            }
        }
    } catch (error) {
        console.error('ERROR:', error.message);
        process.exit(1);
    }
    if (!ok) process.exit(1);
})().catch((error) => {
    console.error('ERROR:', error.message);
    process.exit(1);
});
