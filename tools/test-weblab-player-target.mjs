import fs from 'node:fs';

const configPath =
    'D:\\Apps\\MPV-WebLab\\url-scheme-handler-lab\\config.json';
const expectedPlayerPath = 'D:\\Apps\\MPV-WebLab\\mpvnet.exe';
const expectedPlayerHash =
    'A2291AC6A77394F43021ADB7BF1E57AEBBC6D7796BC5212CFE8ACBA6A15B0379';

const config = JSON.parse(fs.readFileSync(configPath, 'utf8'));
if (config.is_registry_added !== false ||
    !Array.isArray(config.apps) ||
    config.apps.length !== 1 ||
    config.apps[0]?.name !== 'MPVNET' ||
    config.apps[0]?.path !== expectedPlayerPath) {
    throw new Error('deployed WebLab config does not target the isolated player');
}
if (!fs.existsSync(expectedPlayerPath)) {
    throw new Error('isolated WebLab player executable is unavailable');
}

const { createHash } = await import('node:crypto');
const playerHash = createHash('sha256')
    .update(fs.readFileSync(expectedPlayerPath))
    .digest('hex')
    .toUpperCase();
if (playerHash !== expectedPlayerHash) {
    throw new Error('isolated WebLab player differs from the stable baseline');
}

console.log('WebLab deployed player target passed');
