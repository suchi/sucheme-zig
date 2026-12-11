# 段階11 スライス 11a のレビューの記録

[suchi/sucheme-zig#386](https://github.com/suchi/sucheme-zig/pull/386)(先頭 `0ccf07e`)に対する、親のセッションの独立レビューの結果である。必須は 0 件、推奨は 2 件、任意は 4 件だった。すべて PR の中で対応した。

## 推奨(PR の中で直した)

- `#!fold-case` の状態が `evalFrom` の外に漏れていた。`evalFrom` の文字列で立てた指令が、後の `eval` の入力に効き、REPL の入力で立てた指令が、`evalFrom` の文字列に効いた。R7RS 2.1 は、指令の効果を同じポートの後続に限る。`evalFrom` の文字列を、それだけで1つのポートとして扱うことにした。畳まない状態から読み始め(`sucheme <file>` と同じ)、評価のあと元の状態に戻す。両方向の漏れを調べるテストを足し、2つのミューテーション(戻しの除去、畳まない状態から始めることの除去)で、テストが落ちることを確かめた。
- 始まりの行か桁に 0 を渡すと、誤りの種類で結果が食い違った。呼び出しの位置(`Spot`)は行 0 を「位置なし」とするので、実行時の誤りは位置を返さず、展開の誤りは `t.scm:0:0` を返した。`evalFrom` の先頭で、行と桁が 1 以上であることを `std.debug.assert` で確かめ、`Origin` の doc に 1 から数えることを書いた。この表明を消すミューテーションは、単体テストでは落ちない(表明が落とすのは、テストの失敗でなく panic である)。表明が守る範囲は、doc と表明そのものによる。

## 任意(PR の中で直した)

- `Session.diagnosticAt` と `Interpreter.diagnosticInputAt` の doc に、`evalFrom`(`input_start`)では始まりの位置から数えることを足した。
- ADR-0061 は、11a がリーダと位置の表(`src/reader.zig`、`src/positions.zig`)に触れると見込んでいたが、実装は触れずに済んだ(`Reader.cursor` の始まりを `src/sucheme.zig` の `startEval` で置く)。ADR は上書きせず、計画書 0033 の 11a の進捗の行に書いた。
- 計画書 0033 の「確かめられなかったこと」の、名前のある評価での `load` と `include` の相対の名前に答えた。`file_name` は位置の表の名前にしか使われない。`load` は作業ディレクトリから開き、`include` は読んでいる最中のファイルから、無ければ作業ディレクトリから開く(`src/syntax/source.zig` の `currentOrigin` と `workingOrigin`)。`sucheme <file>` も `evalFrom` も、最上位のファイルを読んでいる最中のファイルに積まないので、どちらも作業ディレクトリから開く。結論は、計画書の 11a の進捗の行に書いた。
- `file_name` に `origin.name` をそのまま入れ、`if (origin.name.len == 0) null else origin.name` の分岐を消した。`file_name` は `addFile(self.file_name orelse "")` にしか使われないので、null と空の名前は同じ結果になる。
