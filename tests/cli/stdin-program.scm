; `sucheme - a -x` に標準入力から渡すプログラム(build.zig の test_step)。
; 引数と、読み終えた標準入力の `read` と、`exit` の値を確かめる。
(import (scheme base) (scheme write) (scheme read) (scheme process-context))
(write (command-line))
(newline)
(write (eof-object? (read)))
(newline)
(exit 7)
(display "never")
