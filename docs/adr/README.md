# ADR(アーキテクチャ決定記録)

技術選択・設計判断を記録する。1決定=1ファイルで`NNNN-title.md`(4桁ゼロ埋め連番・タイトルは英語kebab-case)、本文は日本語。テンプレート: [0000-template.md](0000-template.md)。

## 運用ルール

- 技術選択・設計判断をしたら必ずADRを残す。番号は既存の最大値+1。作成したら下の一覧に追加する。
- 既存ADRの決定内容の書き換えは禁止。本文の加筆・削除・取り消し線による差し替えを行わない。許される編集は次の2つに限る。
  1. 下の非推奨化手順(ステータス変更と冒頭への追記)。
  2. 決定を変えない追記。前提が変わったことや、別のADRが一部を置き換えたことを知らせる場合に使う。ステータスは変えない。書く位置と形は1つに決める。冒頭のメタデータ行の直後に空行をはさみ、`> YYYY-MM-DD 追記: ...` の引用ブロックで書く。本文中には書かない。複数回追記する場合は同じブロックに段落を足し(`>` だけの行で区切る)、段落ごとに `YYYY-MM-DD 追記:` を書く。ブロックの先頭の日付だけでは、後から足した段落がいつ書かれたか分からなくなる。
- 非推奨のADRにも2の追記を足してよい。その場合、`> 非推奨理由: ...` のブロックを先に、`> YYYY-MM-DD 追記: ...` のブロックを後に置く。非推奨になった理由が最初に読まれるようにするためである。追記を消して非推奨理由に置き換えてはならない。本文の削除と同じく記録を失う。
- 上の形に合っていない既存の追記を、形だけ上に合わせる編集は許す。中身を変えない場合に限る。
- 「既存」は `main` にある ADR の、`main` にある記述を指す。次の2つはその PR がマージされるまで直してよい。同じ PR の中で作った ADR の本文と、同じ PR の中で足した追記の文面である。レビュー指摘への対応で未マージの記述に追記の履歴を残すと、決定が変わっていないのに変わったように読める。`main` にある記述は引き続き直せない。
- 決定が変わったら:
  1. 旧ADRのステータスを`採用`から`非推奨`に変え、冒頭に追記する:

     ```markdown
     - ステータス: ~~採用~~ 非推奨 → [ADR-NNNN: new-title](NNNN-new-title.md) に置き換え

     > 非推奨理由: ...
     ```

  2. 次の番号で新ADRを作成し、置き換えを明記する:

     ```markdown
     - 置き換え: [ADR-NNNN: old-title](NNNN-old-title.md) を非推奨とし、本ADRが最新の決定となる
     ```

  3. 下の一覧を更新し、非推奨を明示する。
- レビュー指摘を受けても技術的・環境的理由で現状を維持する場合は、該当コードに1〜3行の`Why:`コメント(ADR番号を参照)を書き、ADRにも記録する。

## 一覧

| 番号 | タイトル | ステータス | 日付 |
| --- | --- | --- | --- |
| [0000](0000-template.md) | テンプレート | - | - |
| [0001](0001-zig-version-pinning.md) | Zig 0.17.0 への固定と API ノートの整備 | 採用 | 2026-10-04 |
| [0002](0002-value-representation.md) | Scheme値は Zig のタグ付き union で表現する | 採用 | 2026-10-04 |
| [0003](0003-precise-mark-sweep-gc.md) | 非移動型の精密マーク・スイープGCを採用する | 採用 | 2026-10-04 |
| [0004](0004-cek-machine-evaluator.md) | 評価器は明示的な継続を持つCEK機械とする | 採用 | 2026-10-04 |
| [0005](0005-hygienic-expander-by-renaming.md) | 衛生性は構文環境と別名による改名で実現する | 非推奨([0019](0019-denotations-and-identifier-resolution.md)に置き換え) | 2026-10-04 |
| [0006](0006-library-system-and-scheme-level-stdlib.md) | 標準ライブラリは可能な限り Scheme で書く | 採用 | 2026-10-04 |
| [0007](0007-numeric-tower-scope.md) | 完全な数値塔を実装する | 採用 | 2026-10-04 |
| [0008](0008-string-representation.md) | 文字列は UTF-8 バイト列と ASCII 判定フラグで表現する | 採用 | 2026-10-04 |
| [0009](0009-wasm-freestanding-and-zero-dependency-web-ui.md) | WASM は freestanding とし、Web UI は依存パッケージを持たない | 採用 | 2026-10-04 |
| [0010](0010-ci-cd-and-release-strategy.md) | CIのテストは Linux と Windows に限り、macOS はビルド保証のみとする | 採用 | 2026-10-04 |
| [0011](0011-github-pages-pr-preview.md) | GitHub Pages は gh-pages ブランチ方式とし、PRごとのプレビューを配置する | 非推奨([0021](0021-no-github-pages-defer-hosting.md)に置き換え) | 2026-10-04 |
| [0012](0012-repository-visibility-public.md) | リポジトリを public にする | 非推奨([0020](0020-repository-visibility-private.md)に置き換え) | 2026-10-04 |
| [0013](0013-testing-strategy-and-conformance-suite.md) | テストは3層構成とし、外部の準拠スイートをベンダリングする | 採用 | 2026-10-04 |
| [0014](0014-repl-line-editor-boundary.md) | 行編集は抽象境界のみ先に定め、実装方式は段階7で決める | 採用 | 2026-10-04 |
| [0015](0015-mit-license.md) | MIT ライセンスを採用する | 非推奨([0022](0022-unlicensed-proprietary.md)に置き換え) | 2026-10-04 |
| [0016](0016-exception-handler-as-dynamic-point.md) | 例外ハンドラの切り替えを動的状態の点として表す | 採用 | 2026-10-04 |
| [0017](0017-self-hosted-adversarial-review.md) | レビューは自前の敵対的レビューを主とする | 非推奨([0023](0023-mandatory-zero-convergence.md)に置き換え) | 2026-10-04 |
| [0018](0018-incremental-vertical-slices.md) | 通しで動く縦切りを積み上げ、やり残しを明示して漸進的に進める | 採用 | 2026-10-05 |
| [0019](0019-denotations-and-identifier-resolution.md) | 衛生性は構文環境と別名による改名で実現し、意味は6種とする | 採用 | 2026-10-05 |
| [0020](0020-repository-visibility-private.md) | リポジトリを private にする | 非推奨([0052](0052-repository-visibility-public-again.md)に置き換え) | 2026-10-06 |
| [0021](0021-no-github-pages-defer-hosting.md) | GitHub Pages は使わず、Web UI の配置は計画の後半まで行わない | 非推奨([0056](0056-deploy-web-ui-to-github-pages.md)に置き換え) | 2026-10-06 |
| [0022](0022-unlicensed-proprietary.md) | ライセンスを付与せず UNLICENSED として非公開を明示する | 非推奨([0050](0050-relicense-under-mit.md)に置き換え) | 2026-10-07 |
| [0023](0023-mandatory-zero-convergence.md) | 自前の敵対的レビューの収束条件を必須の新規指摘ゼロとする | 非推奨([0027](0027-severity-by-consequence-and-a-cost-side-stop.md)に置き換え) | 2026-10-07 |
| [0024](0024-closed-spelling-sets.md) | 検証ツールは受理する綴りの集合を閉じ、知らない綴りを報告する | 非推奨([0026](0026-verify-facts-about-code-not-prose.md)に置き換え) | 2026-10-08 |
| [0025](0025-permission-policy-guard-in-hooks.md) | 承認の判断はフックに置き、許可リストは日常操作まで広げる | 採用 | 2026-10-08 |
| [0026](0026-verify-facts-about-code-not-prose.md) | 機械検査の対象をコードと生成物についての事実に限る | 採用 | 2026-10-08 |
| [0027](0027-severity-by-consequence-and-a-cost-side-stop.md) | 指摘の重要度を帰結で定め、レビューを費用の側で止める | 採用 | 2026-10-08 |
| [0028](0028-review-harness-in-repo.md) | 実機確認のハーネスをリポジトリに置き、Python で書く | 採用 | 2026-10-09 |
| [0029](0029-no-tail-marks-in-stage-1-machine.md) | 段階1の機械は戻り先のフレームを積まず、末尾位置の印を持たない | 採用 | 2026-10-09 |
| [0030](0030-lexical-address-width-u32.md) | 字句アドレスは u32 とし、超える入れ子は実装制限として報告する | 採用 | 2026-10-09 |
| [0031](0031-gc-at-machine-step-boundaries.md) | GC は機械のステップの境目で実行し、確保の内部では実行しない | 採用 | 2026-10-10 |
| [0032](0032-ci-zig-cache-saved-only-by-successful-runs.md) | CI の Zig キャッシュは、成功した実行だけが、ビルド入力から決まるキーで保存する | 採用 | 2026-10-11 |
| [0033](0033-aarch64-built-but-not-tested.md) | aarch64 は自動テストの対象に加えない | 採用 | 2026-10-12 |
| [0034](0034-release-shape.md) | リリースは ReleaseSafe の成果物を下書きで作り、チェックサムだけを付けて配る | 採用 | 2026-10-12 |
| [0035](0035-stage-2-gc-roots-and-raise-reserve.md) | 段階2の GC のルートと境目を決め、条件オブジェクトを予約領域つきでヒープに置く | 採用 | 2026-10-13 |
| [0036](0036-windows-tests-in-the-slow-tier.md) | Windows のテストは層2 で走らせ、層2 は main への push で走らせない | 採用 | 2026-10-13 |
| [0037](0037-core-library-exposed-in-stage-2.md) | `(sucheme core)` を段階2の間だけ利用者に公開し、段階3で隠す | 採用 | 2026-10-14 |
| [0038](0038-wasm-entry-layer-allocations-outside-the-accounting.md) | WASM の入口層が確保する、計上の外のものを、エントリ層の例外として認める | 採用 | 2026-10-15 |
| [0039](0039-standard-environment-installed-at-init.md) | 最上位の初期環境は初期化で `(scheme base)` を読み込んで作り、読み込みもヒープの上限に計上する | 採用 | 2026-10-19 |
| [0040](0040-core-ir-in-the-gc-heap.md) | コアIRの節点を GC ヒープに置き、最上位の表を常に上限に数え、未束縛のセルを弱く持つ | 採用 | 2026-10-20 |
| [0041](0041-bsd-name-clause-attribution-not-endorsement.md) | 取り込んだ準拠スイートの著者名は出典としてだけ使い、推奨や認定と読める形では使わない | 採用 | 2026-10-20 |
| [0042](0042-keep-replaced-cells-without-a-value.md) | 値の無いまま置き換えた最上位のセルは、未束縛の報告のために表が持つ | 採用 | 2026-10-21 |
| [0043](0043-loading-library-holds-unbound-cells-strongly.md) | 定義の途中のライブラリの表は、未束縛のセルを強く持つ | 採用 | 2026-10-21 |
| [0044](0044-machine-step-limit-not-catchable.md) | 機械の歩数の上限は、周回を数え、ハンドラで捕まえられない誤りで形式を打ち切る | 採用 | 2026-10-21 |
| [0045](0045-fuzz-the-whole-interpreter.md) | ファジングの対象に、インタプリタ全体を通す対象を足し、別のテストのバイナリに置く | 採用 | 2026-10-23 |
| [0046](0046-skip-slow-tier-for-docs-only-prs.md) | 文書だけの PR では、層2 と Preview を起動しない | 採用 | 2026-10-24 |
| [0047](0047-slow-unit-tests-default-to-releasesafe.md) | 規模を試す層の単体テストは、既定で ReleaseSafe で走らせる | 採用 | 2026-10-24 |
| [0048](0048-run-the-examples-of-the-user-documentation.md) | 利用者向けの文書のコードを全コミットで走らせ、出力を変える PR が例を直す | 採用 | 2026-10-29 |
| [0049](0049-line-editor-in-zig-minimal-core-first.md) | 行編集は Zig で自前に作り、最小の核から先に組み込む | 採用 | 2026-11-12 |
| [0050](0050-relicense-under-mit.md) | ライセンスを MIT にする | 採用 | 2026-11-20 |
| [0051](0051-narrow-stage-7-and-release-v1-1-0.md) | 段階7の範囲を改め、識別子の補完と差分読み取りを外して v1.1.0 を出す | 採用 | 2026-11-21 |
| [0052](0052-repository-visibility-public-again.md) | リポジトリを public にする | 採用 | 2026-11-21 |
| [0053](0053-resumable-machine-step-budget.md) | 機械は歩数の予算で制御を戻し、停止中のレジスタを GC のルートにして再開できる | 採用 | 2026-11-21 |
| [0054](0054-call-node-source-spots.md) | 手続き呼び出しの節点に詰めた位置を持たせ、誤りを起こした最も内側の呼び出しの位置を診断に載せる | 採用 | 2026-11-22 |
| [0055](0055-input-wait-by-retrying-the-call.md) | 入力待ちは、何も消費しない読み取りを機械が保存して、入力が届いてからやり直す | 採用 | 2026-11-22 |
| [0056](0056-deploy-web-ui-to-github-pages.md) | Web UI を GitHub Pages に、リリースの公開と手動の起動で配置する | 採用 | 2026-11-22 |
| [0057](0057-native-interrupt-by-signal-flag.md) | 対話の REPL は、評価の間だけ入れる信号ハンドラで割り込みの印を立て、評価だけを捨てる | 採用 | 2026-11-29 |
| [0058](0058-windowed-render-and-bracketed-paste.md) | 編集中の描画は端末の高さの窓に限り、貼り付けは括弧つき貼り付けで1回だけ描く | 採用 | 2026-11-30 |
| [0059](0059-presentation-layers-over-a-session-entry.md) | 表示の層は、コアの入口 `Session` だけを通して使う | 採用 | 2026-12-02 |
| [0060](0060-alternate-screen-owned-apart-from-raw-mode.md) | 代替画面は生モードと別の所有者にし、大きさの変化は待ち時間つきの確認で見つける | 採用 | 2026-12-03 |
| [0061](0061-session-eval-origin-and-editor-buffer.md) | `Session` は始まりの位置を受け取って評価し、誤りの位置を名前つきの値で返す。エディタは行編集のバッファを流用する | 採用 | 2026-12-11 |
| [0062](0062-terminal-stop-and-windows-restore-order.md) | 端末の一時停止で戻して入り直し、Windows の戻す順序を生モードから先にする | 採用 | 2026-12-11 |
| [0063](0063-session-pause-between-slices.md) | `Session` は評価の区切りごとに呼び出し側の口を呼び、TUI は間隔を置いて画面を描き直す | 採用 | 2026-12-13 |
| [0064](0064-console-input-from-the-input-pane.md) | 評価中のプログラムの入力は、TUI が入力欄で読む読み手を `Session` のコンソールの入力に渡して与える | 採用 | 2026-12-13 |
| [0065](0065-hygienic-top-level-definitions-from-macros.md) | マクロが導入した最上位の定義は、別名そのものを最上位の表の副表に束縛する | 採用 | 2026-12-19 |
| [0066](0066-unbound-variable-spots.md) | 大域変数の参照と `set!` の節点に、それを含む最も内側の、位置を記録した形式の位置を持たせる | 採用 | 2026-12-19 |
| [0067](0067-spot-marks-for-procedures-without-places.md) | 位置を持たない手続きへの呼び出しの位置を、継続の印に残し、位置の無い誤りに出す | 採用 | 2026-12-20 |
| [0068](0068-divide-and-conquer-digit-conversion.md) | 長い整数の書き出しと読み取りは桁を分けて行い、書き出しの除算は逆数を掛けて求める | 採用 | 2026-12-24 |
