<?php
if ($_SERVER['REQUEST_URI'] === '/') {
    header('Content-Type: text/plain; charset=utf-8');
    echo "hello, world\n";
} elseif ($_SERVER['REQUEST_URI'] === '/json') {
    header('Content-Type: application/json');
    echo json_encode(['message' => 'hello, world', 'id' => 42, 'tags' => ['a', 'b']]);
} else {
    http_response_code(404);
    echo "not found\n";
}
