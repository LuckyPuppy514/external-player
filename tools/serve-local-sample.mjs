import fs from 'node:fs';
import http from 'node:http';
import path from 'node:path';

const port = Number(process.argv[2]);
const samplePath = path.resolve(process.argv[3] || '');
if (!Number.isInteger(port) || port < 1 || port > 65535 ||
    !fs.existsSync(samplePath)) {
    process.exit(2);
}

const sample = fs.statSync(samplePath);
let activeRequests = 0;
let shutdownTimer;

function scheduleShutdown() {
    if (activeRequests !== 0 || shutdownTimer) {
        return;
    }
    shutdownTimer = setTimeout(() => server.close(() => process.exit(0)), 15000);
}

const server = http.createServer((request, response) => {
    const requestPath = new URL(
        request.url || '/',
        'http://127.0.0.1',
    ).pathname;
    if (requestPath !== '/sample.mp4') {
        response.writeHead(404);
        response.end();
        return;
    }

    activeRequests++;
    let start = 0;
    let end = sample.size - 1;
    const range = request.headers.range;
    if (range) {
        const match = /^bytes=(\d*)-(\d*)$/i.exec(range);
        if (!match) {
            response.writeHead(416);
            response.end();
            activeRequests--;
            scheduleShutdown();
            return;
        }
        if (match[1]) start = Number(match[1]);
        if (match[2]) end = Number(match[2]);
        if (!match[1] && match[2]) {
            const suffixLength = Number(match[2]);
            start = Math.max(0, sample.size - suffixLength);
        }
        end = Math.min(end, sample.size - 1);
        if (start > end || start >= sample.size) {
            response.writeHead(416);
            response.end();
            activeRequests--;
            scheduleShutdown();
            return;
        }
    }

    const partial = Boolean(range);
    const headers = {
        'Accept-Ranges': 'bytes',
        'Cache-Control': 'no-store',
        'Content-Length': end - start + 1,
        'Content-Type': 'video/mp4',
    };
    if (partial) {
        headers['Content-Range'] = `bytes ${start}-${end}/${sample.size}`;
    }
    response.writeHead(partial ? 206 : 200, headers);
    if (request.method === 'HEAD') {
        response.end();
        activeRequests--;
        scheduleShutdown();
        return;
    }

    const stream = fs.createReadStream(samplePath, { start, end });
    stream.on('error', () => response.destroy());
    stream.on('close', () => {
        activeRequests--;
        scheduleShutdown();
    });
    stream.pipe(response);
});

server.listen(port, '127.0.0.1', scheduleShutdown);
setTimeout(() => server.close(() => process.exit(0)), 120000);
