import fs from 'node:fs';

const handlerPath =
    'D:\\Apps\\MPV-WebLab\\url-scheme-handler-lab\\url-scheme-handler-lab.exe';
const image = fs.readFileSync(handlerPath);

if (image.length < 256 ||
    image.toString('ascii', 0, 2) !== 'MZ') {
    throw new Error('WebLab handler is not a valid Windows executable');
}

const peOffset = image.readUInt32LE(0x3c);
if (peOffset + 96 > image.length ||
    image.toString('ascii', peOffset, peOffset + 4) !== 'PE\u0000\u0000') {
    throw new Error('WebLab handler has an invalid PE header');
}

const optionalHeaderOffset = peOffset + 24;
const optionalHeaderMagic = image.readUInt16LE(optionalHeaderOffset);
if (optionalHeaderMagic !== 0x10b && optionalHeaderMagic !== 0x20b) {
    throw new Error('WebLab handler has an unsupported optional header');
}

const subsystem = image.readUInt16LE(optionalHeaderOffset + 68);
const windowsGuiSubsystem = 2;
if (subsystem !== windowsGuiSubsystem) {
    throw new Error('WebLab handler is not built for background windowless launch');
}

console.log('WebLab handler windowless subsystem passed');
