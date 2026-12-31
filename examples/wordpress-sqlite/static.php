<?php
/**
 * Sends a stylesheet, script, font or image that exists only in this container:
 * WordPress core, themes and plugins. OpenResty calls it for the extensions below.
 * DOCUMENT_URI is already decoded and holds no "..": nginx resolves the path first.
 */
$types = [
    'css'   => 'text/css',
    'js'    => 'application/javascript',
    'png'   => 'image/png',
    'jpg'   => 'image/jpeg',
    'jpeg'  => 'image/jpeg',
    'gif'   => 'image/gif',
    'ico'   => 'image/x-icon',
    'svg'   => 'image/svg+xml',
    'webp'  => 'image/webp',
    'avif'  => 'image/avif',
    'woff'  => 'font/woff',
    'woff2' => 'font/woff2',
    'ttf'   => 'font/ttf',
    'eot'   => 'application/vnd.ms-fontobject',
];

$file = $_SERVER['DOCUMENT_ROOT'] . $_SERVER['DOCUMENT_URI'];
$type = $types[strtolower(pathinfo($file, PATHINFO_EXTENSION))] ?? null;

$stream = $type !== null && is_file($file) ? @fopen($file, 'rb') : false;

if ($stream === false) {
    http_response_code(404);
    exit;
}

header("Content-Type: $type");
header('Content-Length: ' . fstat($stream)['size']);
header('Cache-Control: max-age=2592000'); // 30 days
fpassthru($stream);
