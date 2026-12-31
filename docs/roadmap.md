# ロードマップと進捗

リポジトリから進捗が読み取れるようにするための単一の表。段階の完了条件を満たしたらチェックを入れ、同じ PR でこのファイルを更新する。

各段階は、リーダからプリンタまでネイティブとブラウザの両方で通しで動く状態を作る([ADR-0018](adr/0018-incremental-vertical-slices.md))。層を1つずつ完成させる進め方は採らない。段階の終わりに「確定したこと」と「残していること」を記録する。

「残していること」の欄は、その段階で決めずに後の段階へ回した事項を指す([design/open-questions.md](design/open-questions.md) の行)。未着手の作業項目のことではない。作業の進み具合は各段階のチェックボックスが正である。

作業範囲の全体は [plans/0001-sow.md](plans/0001-sow.md) にある。設計は [design/](design/) に、決定は [adr/](adr/) に、実装時に決めることは [design/open-questions.md](design/open-questions.md) にある。

## 現在地

| 項目 | 状態 |
| --- | --- |
| 現在の段階 | 段階8(Web UIの本格化)は、v1.2.0 で完了した(実装の最後のスライスは 2026-11-23 17:59 JST のマージ。リリースの公開は 2026-11-24 12:55 JST)。v1.2.0 の準備(スライス 8z。版を `1.2.0` にし、[リリースノート](releases/v1.2.0.md)を書いた)の PR のマージコミットに、タグが打たれた。公開の手順は [handoff.md](handoff.md) にある。公開で `pages.yml` が起動して成功し、環境 `github-pages` の保護規則が、ref がタグの起動を許すことが確かめられた([ADR-0056](adr/0056-deploy-web-ui-to-github-pages.md) の 2026-11-24 の追記)。段階8の計画書は [plans/0030-phase8-web-ui.md](plans/0030-phase8-web-ui.md) で、段階8の間は `current_stage` が 8 だった。段階7(REPLの編集機能)は、v1.1.0 で完了した(2026-11-21 14:22 JST に公開)。段階7の計画書は [plans/0021-stage7-8-early-parts.md](plans/0021-stage7-8-early-parts.md) で、段階7の範囲は [ADR-0051](adr/0051-narrow-stage-7-and-release-v1-1-0.md) で改めた。行編集の最小の核(スライス 7h、7a、7f、7b、7c、7d、7g、7j)と、核のあとの括弧の対応表示(7e)、複数行の編集と再描画(7m)、履歴のファイルへの保存(7n)、Windows の生モード(7i)は main に入った。端末から起動した REPL で、Emacs の標準のキー割り当てによる編集、複数行の編集、履歴(上下の移動、逐次検索、ファイルへの保存)、括弧の対応の表示ができる。Windows のコンソールでは、複数行の編集、履歴、Emacs のキーを実機で確かめた(終了時のモードの復元、日本語の入力と表示、旧来のコンソールは未確認である)。識別子の補完(7k)と差分読み取り(7l)は、着手しておらず、段階7から外して「段階7の後続の作業」の節に置いた。v1.1.0 は、この状態を出した通常のリリースで、リリースノートは [releases/v1.1.0.md](releases/v1.1.0.md) である。進捗は計画書の表が正である。段階1は v0.1.0 で、段階2は v0.2.0 で、段階3は v0.3.0 で、段階4は v0.4.0 で、段階5は v0.5.0 で、段階6は v1.0.0 で、段階7は v1.1.0 で完了した(段階1のスライスは [plans/0003-phase1-minimal-slice.md](plans/0003-phase1-minimal-slice.md)、完了の手続きは [plans/0013-stage1-completion.md](plans/0013-stage1-completion.md)。段階2の実装計画と進捗は [plans/0014-phase2-core-language.md](plans/0014-phase2-core-language.md)、段階3は [plans/0016-phase3-scheme-stdlib.md](plans/0016-phase3-scheme-stdlib.md)、段階4は [plans/0018-phase4-numeric-tower-unicode.md](plans/0018-phase4-numeric-tower-unicode.md)、段階5は [plans/0019-phase5-ports-and-io.md](plans/0019-phase5-ports-and-io.md) が正である)。段階6の全体の計画書は [plans/0028-phase6-conformance.md](plans/0028-phase6-conformance.md) で、スライス 6j から 6r と 6z のリリースの準備が済み、v1.0.0 が公開された(タグは、準備の PR のマージコミット `5c91951`(コミットは 2026-11-08 06:08 JST)を指し、2026-11-09 06:53 JST に作られ、2026-11-09 07:07 JST に公開された)。段階6の一部(準拠スイートの取り込み、ファジング)は、並行のレーンで先に進めている([plans/0020-conformance-harness-early.md](plans/0020-conformance-harness-early.md)、[plans/0025-fuzzing-the-evaluator.md](plans/0025-fuzzing-the-evaluator.md)。レーンの運用は [plans/0017-parallel-lanes.md](plans/0017-parallel-lanes.md))。計画書のない段階の実装は始めない([plans/README.md](plans/README.md))。段階の数値は `build.zig` の `current_stage` が正で、直前のリリースの次の段階を表す。上げると `zig build check-docs` が新しい行をCIに要求する。`current_stage` は、v1.1.0 の公開で段階7が完了したので、スライス 8s の2つ目の PR で 8 に上げた。検証コマンドの表に、段階7と段階8の行はまだ無いので、上げても CI に要求される行は増えなかった(`zig build check-docs` で確かめた)。段階7の行は、その行が指す step が `build.zig` に実在するときに足す(AGENTS.md の検証コマンドの節)。段階6の行(`zig build test-conformance`)は、`ci.yml` の `test` ジョブと `full.yml` の `windows` ジョブにある(ワークフローの変更は suchi/sucheme-zig#250 で承認された)。段階9(段階7の後続の作業の完了)の計画書 [plans/0031-phase9-stage7-followups.md](plans/0031-phase9-stage7-followups.md) は、2026-11-29 に合意された。段階9は開始した。版は `1.3.0-dev` に進めた(スライス 9s の1つ目の PR)。`current_stage` は 9 に上げた(9s の2つ目の PR。検証コマンドの表に段階9の行は無いので、上げても CI に要求される行は増えない。`zig build check-docs` で確かめた)。段階9の実装(スライス 9a-1 から 9f-2)は、すべて main へ入った。最後のマージは 2026-12-01 06:25 JST([suchi/sucheme-zig#355](https://github.com/suchi/sucheme-zig/pull/355))である。v1.3.0 の準備(スライス 9z。版を `1.3.0` にし、[リリースノート](releases/v1.3.0.md)を書いた)の PR は、2026-12-01 20:46 JST にマージされ、そのマージコミット `9b28174` にタグ `v1.3.0` が打たれた。段階9は v1.3.0 で完了し、リリースは 2026-12-02 20:33 JST に公開された(手順は [handoff.md](handoff.md))。公開で `pages.yml` が起動して成功し、サイトの WASM に版 `1.3.0` の文字列があることを確かめた。Windows と macOS の実機での確認(スライス 9y)は、完了条件に入れていない。段階10(端末の画面 TUI の最初の版)の計画書 [plans/0032-phase10-tui-and-presentation-layers.md](plans/0032-phase10-tui-and-presentation-layers.md) は、2026-12-02 に合意された。段階10は開始した。`current_stage` は 10 に上げた(10s の2つ目の PR。検証コマンドの表に段階10の行は無いので、上げても CI に要求される行は増えない。`zig build check-docs` で確かめた)。段階10の実装(スライス 10a から 10e)は、すべて main へ入った。最後のマージは 2026-12-06 06:06 JST([suchi/sucheme-zig#371](https://github.com/suchi/sucheme-zig/pull/371))である。先行版 v1.4.0-pre.1(実装の最後のマージまでを含む。[リリースノート](releases/v1.4.0-pre.1.md))は、準備の PR([suchi/sucheme-zig#373](https://github.com/suchi/sucheme-zig/pull/373))のマージコミット `354281b` にタグが打たれ、2026-12-07 16:28 JST に pre-release として公開された。v1.4.0 の準備(スライス 10z。版を `1.4.0` にし、[リリースノート](releases/v1.4.0.md)を書いた)の PR は、2026-12-07 16:47 JST にマージされ、そのマージコミット `bbe33b6` にタグ `v1.4.0` が打たれた。段階10は v1.4.0 で完了し、リリースは 2026-12-07 17:44 JST に公開された(手順は [handoff.md](handoff.md))。公開で `pages.yml` が起動して成功し、サイトの WASM に版 `1.4.0` の文字列があることを確かめた。Windows と macOS の実機での確認は、完了条件に入れていない(計画書 0032 の決定5)。段階11(ファイルを編集して評価できる統合環境。TUI のエディタ)の計画書 0033 は、合意された。段階11は開始した。版は `1.5.0-dev` に進めた(スライス 11s の1つ目の PR)。`current_stage` は 11 に上げた(11s の2つ目の PR。検証コマンドの表に段階11の行は無いので、上げても CI に要求される行は増えない。`zig build check-docs` で確かめた)。段階11の実装(スライス 11a から 11g)は、すべて main へ入った(最後は 2026-12-12 22:40 JST の 11e のマージ。[suchi/sucheme-zig#391](https://github.com/suchi/sucheme-zig/pull/391))。先行版は出していない。v1.5.0 の準備(スライス 11z。版を `1.5.0` にし、[リリースノート](releases/v1.5.0.md)を書いた)の PR([suchi/sucheme-zig#392](https://github.com/suchi/sucheme-zig/pull/392))は、2026-12-13 08:13 JST にマージされ、そのマージコミット `ef136c5` にタグ `v1.5.0` が打たれた。段階11は v1.5.0 で完了し、リリースは 2026-12-13 12:19 JST に公開された(手順は [handoff.md](handoff.md))。公開で `pages.yml` が起動して成功し、サイトの WASM に版 `1.5.0` の文字列があることを確かめた。Windows と macOS の実機での確認は、完了条件に入れていない(計画書 0033 の決定9)。段階11のあとの予定を組み直した。次の段階は、TUI を日常の編集と評価に使える状態にする段階とし、計画書 [plans/0034-phase12-tui-for-daily-use.md](plans/0034-phase12-tui-for-daily-use.md) は、2026-12-13 に合意された(決定 7 点。ユーザーが勧める案を選ぶ委任で答えたもので、委任のもとの決定である)。デバッガと GUI の見通しは、言語の残り、数の演算、性能の後ろへ動かした(決定7)。段階12は開始した。版は `1.6.0-dev` に進めた(スライス 12s の1つ目の PR)。`current_stage` は 12 に上げた(12s の2つ目の PR。検証コマンドの表に段階12の行は無いので、上げても CI に要求される行は増えない。`zig build check-docs` で確かめた)。同じ PR で、roadmap の段階の番号を決定7の順に付け直し、デバッガを段階16、GUI を段階17とした(下の「段階12以降の見通し」の節)。段階12の実装(スライス 12a から 12f)は、すべて main へ入った(最後は 2026-12-15 22:36 JST の 12f のマージ。[suchi/sucheme-zig#402](https://github.com/suchi/sucheme-zig/pull/402))。Linux の実際の端末での確認(スライス 12y)の手順書は [suchi/sucheme-zig#403](https://github.com/suchi/sucheme-zig/pull/403) で、確認は v1.6.0 のあとに行う(段階12の完了条件から外した。計画書 0034 の決定5の改め)。v1.6.0 の準備(スライス 12z。版を `1.6.0` にし、[リリースノート](releases/v1.6.0.md)を書いた)の PR([suchi/sucheme-zig#404](https://github.com/suchi/sucheme-zig/pull/404))は、12y の手順書の PR のあとの 2026-12-18 16:39 JST にマージされ、そのマージコミット `2a5c646` にタグ `v1.6.0` が打たれた。段階12は v1.6.0 で完了し、リリースは 2026-12-18 18:49 JST に公開された(手順は [handoff.md](handoff.md))。公開で `pages.yml` が起動して成功し、サイトの WASM に版 `1.6.0` の文字列があることを確かめた。先行版は出していない。Windows と macOS の実機での確認は、完了条件に入れていない(計画書 0034 の決定5)。12y の人による確認は、v1.6.0 のあとに回したまま、まだ行っていない。段階13(言語の残り)の計画書 [plans/0035-phase13-language-leftovers.md](plans/0035-phase13-language-leftovers.md) は、2026-12-18 に合意された(決定 7 点。ユーザーが勧める案を選ぶ委任で答えたもので、委任のもとの決定である)。段階13は開始した。版は `1.7.0-dev` に進めた(スライス 13s の1つ目の PR)。`current_stage` は 13 に上げた(13s の2つ目の PR。検証コマンドの表に段階13の行は無いので、上げても CI に要求される行は増えない。`zig build check-docs` で確かめた)。roadmap の段階の番号は付け直していない(計画書 0035 の決定6)。段階13の実装(スライス 13a から 13d)は、すべて main へ入った(最後は 2026-12-22 16:25 JST の 13d のマージ。[suchi/sucheme-zig#414](https://github.com/suchi/sucheme-zig/pull/414))。v1.7.0 の準備(スライス 13z。版を `1.7.0` にし、[リリースノート](releases/v1.7.0.md)を書いた)の PR([suchi/sucheme-zig#415](https://github.com/suchi/sucheme-zig/pull/415))は、2026-12-22 19:30 JST にマージされ、そのマージコミット `b4b4bfd` にタグ `v1.7.0` が打たれた。段階13は v1.7.0 で完了し、リリースは 2026-12-22 20:02 JST に公開された(手順は [handoff.md](handoff.md))。公開で `pages.yml` が起動して成功し、サイトの WASM に版 `1.7.0` の文字列があることを確かめた。先行版は出していない(計画書 0035 の決定7)。段階14(数の演算の費用と結果)の計画書は [plans/0036-phase14-numeric-costs-and-results.md](plans/0036-phase14-numeric-costs-and-results.md) で、2026-12-23 に合意された(決定 9 点)。段階14は開始した。版は `1.8.0-dev` に進めた(スライス 14s の1つ目の PR)。`current_stage` は 14 に上げた(14s の2つ目の PR。検証コマンドの表に段階14の行は無いので、上げても CI に要求される行は増えない。`zig build check-docs` で確かめた)。roadmap の段階の番号は付け直していない(計画書 0036 の決定7)。段階14の実装(スライス 14a から 14d)は、すべて main へ入った(最後は 2026-12-28 17:53 JST の 14b のマージ。[suchi/sucheme-zig#428](https://github.com/suchi/sucheme-zig/pull/428))。v1.8.0 の準備(スライス 14z。版を `1.8.0` にし、[リリースノート](releases/v1.8.0.md)を書いた)の PR([suchi/sucheme-zig#429](https://github.com/suchi/sucheme-zig/pull/429))は、2026-12-28 18:38 JST にマージされ、そのマージコミット `2f9f745` にタグ `v1.8.0` が打たれた。段階14は v1.8.0 で完了し、リリースは 2026-12-30 11:50 JST に公開された(手順は [handoff.md](handoff.md))。公開で `pages.yml` が起動して成功し、サイトの WASM に版 `1.8.0` の文字列があることを確かめた。先行版は出していない(計画書 0036 の決定8)。段階15(性能)の計画書は [plans/0037-phase15-performance.md](plans/0037-phase15-performance.md) で、合意を待っている |
| 最新リリース | [v1.8.0](https://github.com/suchi/sucheme-zig/releases/tag/v1.8.0)([リリースノート](releases/v1.8.0.md))。段階14の完了を示す通常のリリースで、2026-12-30 11:50 JST に公開した。先行版は出していない。公開のサイトは <https://suchi.github.io/sucheme-zig/> で、サイトの WASM に版 `1.8.0` の文字列がある。ライセンスは MIT である([ADR-0050](adr/0050-relicense-under-mit.md))。1つ前のリリースは [v1.7.0](https://github.com/suchi/sucheme-zig/releases/tag/v1.7.0)([リリースノート](releases/v1.7.0.md))で、段階13の完了を示す通常のリリースとして、2026-12-22 20:02 JST に公開した。その前は [v1.6.0](https://github.com/suchi/sucheme-zig/releases/tag/v1.6.0)([リリースノート](releases/v1.6.0.md))で、段階12の完了を示す通常のリリースとして、2026-12-18 18:49 JST に公開した。その前は [v1.5.0](https://github.com/suchi/sucheme-zig/releases/tag/v1.5.0)([リリースノート](releases/v1.5.0.md))で、段階11の完了を示す通常のリリースとして、2026-12-13 12:19 JST に公開した。その前は [v1.4.0](https://github.com/suchi/sucheme-zig/releases/tag/v1.4.0)([リリースノート](releases/v1.4.0.md))で、段階10の完了を示す通常のリリースとして、2026-12-07 17:44 JST に公開した(その前に、先行版(pre-release)の [v1.4.0-pre.1](releases/v1.4.0-pre.1.md) を 2026-12-07 16:28 JST に出した)。その前は [v1.3.0](https://github.com/suchi/sucheme-zig/releases/tag/v1.3.0)([リリースノート](releases/v1.3.0.md))で、段階9の完了を示す通常のリリースとして、2026-12-02 20:33 JST に公開した。その前は [v1.2.0](https://github.com/suchi/sucheme-zig/releases/tag/v1.2.0)([リリースノート](releases/v1.2.0.md))で、段階8の完了を示す通常のリリースとして、2026-11-24 12:55 JST に公開した。その前は [v1.1.0](https://github.com/suchi/sucheme-zig/releases/tag/v1.1.0)([リリースノート](releases/v1.1.0.md))で、段階7の完了を示す通常のリリースとして、2026-11-21 14:22 JST に公開した。段階6の完了を示すリリースは [v1.0.0](https://github.com/suchi/sucheme-zig/releases/tag/v1.0.0)([リリースノート](releases/v1.0.0.md))で、v1.1.0 の前に、段階7の途中までを含む先行版(pre-release)の [v1.1.0-pre.1](releases/v1.1.0-pre.1.md) と [v1.1.0-pre.2](releases/v1.1.0-pre.2.md) を出した |
| 固定 Zig バージョン | `.zigversion` を参照 |
| R7RS 準拠マトリクス | [status/](status/)(生成されている。1つ目の表は、必須の識別子ごとに、そのライブラリを `import` したときに束縛されるかを見る。`lib/` のエクスポートはスライス 3l で入った。2つ目の表は、準拠スイートの節ごとの結果で、スライス 6f で入った) |

段階ごとの進み具合は下の段階の節のチェックボックスが正である。ここに件数や割合を書くと必ず古くなる。

## 手順と担当モデル

実装は3手順で進める。各手順の区切りでドキュメントを残し、別の環境でも継続できる状態にする。

| 手順 | 内容 | 担当 | 成果物 |
| --- | --- | --- | --- |
| 1 | 設計 | Opus | [design/](design/) と [adr/](adr/) |
| 2 | 具体的実装計画 | Opus | `plans/` の段階ごとの計画書 |
| 3 | 実装 | Sonnet(簡単なものは Haiku) | コードとテスト |

手順1は全体整合性に必要な範囲までとし、1つのモジュールに閉じた詳細は手順3で決める。どちらに属するかの線引きは [ADR-0018](adr/0018-incremental-vertical-slices.md) にある。

## 段階

### 段階0: 足場

- [x] `build.zig` と `build.zig.zon` と `.zigversion`
- [x] Zig 向けの `.gitignore` 追記と `.editorconfig` と `.gitattributes` の追補
- [x] `AGENTS.md` の検証コマンド表を埋める
- [x] ライセンスの決定と `LICENSE` の配置。MIT で始め、private 化の後に UNLICENSED に変え([ADR-0022](adr/0022-unlicensed-proprietary.md))、先行版の配布に合わせて MIT に戻した([ADR-0050](adr/0050-relicense-under-mit.md))
- [x] リポジトリの可視性の決定。段階0で public にし、private にしたのち([ADR-0020](adr/0020-repository-visibility-private.md))、再び public にした([ADR-0052](adr/0052-repository-visibility-public-again.md))
- [x] CI ワークフロー(`AGENTS.md` の検証コマンド表で CI 実行が「全コミット」の行のうち、段階0で使えるもの)
- [x] CI の雛形に、段階1で足すファジングのワークフローの置き場所を決める(定期実行と手動起動。全コミットの CI には入れない)
- [x] `tests/r7rs-required/*.txt` を R7RS 付録Aから抽出
- [x] `.github/dependabot.yml` の担当者をテンプレート由来の値から修正

完了条件: CI が ubuntu と windows の両方でグリーンになり、`zig build test` がローカルでも通る。**2026-10-08 に PR #2 のマージで満たした。** `main` の CI がグリーンになったことを確認済みである。

確定したこと: リポジトリは public とする(2026-11-21、[ADR-0052](adr/0052-repository-visibility-public-again.md)。2026-10-06 の [ADR-0020](adr/0020-repository-visibility-private.md) を置き換えた)。Web UI の配置は段階8で行う([ADR-0021](adr/0021-no-github-pages-defer-hosting.md)。Pages を使わない前提は、public で変わり、配置先は GitHub Pages に決まった。[ADR-0056](adr/0056-deploy-web-ui-to-github-pages.md))。`build.zig` の step は既定・`run`・`test`・`check-docs`・`check-extract` である。どれが毎コミットで要るかは `AGENTS.md` の表が正で、`zig build check-docs` が表と `ci.yml` と `build.zig` の3つを突き合わせる。版の強制は `build.zig` が `.zigversion` と `builtin.zig_version` を比較して行う(`build.zig.zon` の `minimum_zig_version` は Zig が検査しない)。CI は `ubuntu-latest` と `windows-latest` のマトリクス1ジョブで、Zig は `mlugg/setup-zig` を SHA でピン留めして入れる。付録Aの識別子は `tools/extract-r7rs-required` で機械抽出し、`tests/r7rs-required/` に置いた。ライブラリ数と識別子数は [extract-r7rs-required/SOURCE.md](../tools/extract-r7rs-required/SOURCE.md) の表が正で、`zig build check-docs` が実物と照合する。

残していること: なし。段階0で決めた3事項は open-questions.md から消し、決めた内容は上の「確定したこと」と [plans/0002-phase0-scaffolding.md](plans/0002-phase0-scaffolding.md) にある。未着手の作業項目はチェックボックスを参照する。

### 段階1: 通しで動く最小の縦切り

作業は [plans/0003-phase1-minimal-slice.md](plans/0003-phase1-minimal-slice.md) がスライスに割っている。下のチェックボックスは段階の全体で、スライスごとの完了条件はその計画書が正である。1つの PR に段階1の全部を入れると段階0の経緯が繰り返されるので、スライスごとにマージする。

意図的に小さくする。10進整数と記号と手続き呼び出しだけで `(define (fact n) ...)` が動く状態を目標にする。この時点で値表現、ヒープ、GC、機械、リーダ、プリンタ、REPL、WASM、Web UI、CI がすべて最小の形でそろう。以降の段階はこの縦切りを太らせる作業になる。

- [x] 値表現とシンボルのインターン([design/runtime.md](design/runtime.md) の値の表現の段階1の行) (スライス 1a・1b・1h)
- [x] GCヒープの骨格とマーク・スイープ、ルート登録 API (スライス 1g)
- [x] リーダの最小集合(行コメント、真偽値、10進整数、識別子、文字列、リスト、ベクタ、`'`) (スライス 1a・1c・1h・1l の L1)
- [x] プリンタ(`write` と `display`) (スライス 1a・1h)
- [x] コアIRと展開器の最小集合(`quote` `if` `lambda` `set!` `define` `begin` と呼び出し) (スライス 1f)
- [x] CEK機械の実行ループと、段階1の機構に必要な継続フレーム([design/runtime.md](design/runtime.md) の必要なフレームの種類の段階1の行) (スライス 1f)
- [x] 最外の継続への脱出による未処理例外の報告(継続と条件オブジェクトの最小形) (スライス 1b・1f)
- [x] プリミティブ約30個。算術は固定長整数に限る (スライス 1a・1d・1e・1k。一覧は [plans/0010-slices-1k-1l-primitives-and-repl-continuation.md](plans/0010-slices-1k-1l-primitives-and-repl-continuation.md) の 1k の一覧が正で、個数はここに書かない)
- [x] REPL(素朴な行読み取り、完結判定による継続行) (スライス 1a は素朴な行読み取り、スライス 1l が継続行。継続行の判定の費用は、段階 7 の項目に受け入れた制約として記録した)
- [x] リーダのファジングのワークフローの追加(定期実行と手動起動) (スライス 1j-1。リーダのファジングのテストが `src/reader.zig`、ワークフローが `.github/workflows/fuzz.yml`)
- [x] `fuzz.yml` の GitHub 上での動作の確認のうち、手動起動(`workflow_dispatch`)で 1 回動かし、ジョブが時間の上限の内で終わり、失敗した入力が無いときに検査の手順が緑のまま通ること (スライス 1j-1 のマージ後)
- [x] `fuzz.yml` が失敗した入力を見つけたときに、入力が成果物に上がること(`.zig-cache/f/crash` の場所と `include-hidden-files` の要否を含む)。2026-10-12 に、使い捨てのブランチで欠陥(900 バイトを超える入力で失敗)を仕込んで確かめた。ファジングの手順は終了コード 0 で終わり、`fuzz-crash` の成果物が上がり、検査の手順が失敗してジョブが赤になった([実行](https://github.com/suchi/sucheme-zig/actions/runs/38252355736)) (スライス 1j-1 のマージ後)
- [x] WASM のエクスポート([design/platform-and-web.md](design/platform-and-web.md) のエクスポート)と Web UI の最小版 (スライス 1i)
- [x] Web UI をローカルで開く手段(`file://` から始まる取得は Fetch の対象外のため、手段は段階1の計画で決める) (スライス 1i)
- [x] aarch64 を自動テストの対象に加えるかの判断と ADR の作成。判断は加えないで、[ADR-0033](adr/0033-aarch64-built-but-not-tested.md) に書いた([ADR-0010](adr/0010-ci-cd-and-release-strategy.md) の追記が見直しの時点をこの段階と定めた。値表現とGCが入り、アライメント・ポインタ幅・エンディアンに依存する判断が初めてコードに現れる) (スライス 1j-2)
- [x] 準拠マトリクスの最小版(`zig build report` が `docs/status/conformance.md` を生成し、`zig build check-report` が生成し直した結果との一致を検査する)。必須の識別子ごとに、インタプリタが束縛しているかだけを見る。計画は [plans/0011-slice-1m-conformance-report-early.md](plans/0011-slice-1m-conformance-report-early.md) (スライス 1m)
- [x] PR で Web UI を確認するための成果物の添付のワークフロー(`preview.yml`)。`sucheme.wasm` と `web/` を並べたディレクトリを、CI が `upload-artifact` で上げる([ADR-0021](adr/0021-no-github-pages-defer-hosting.md) が配置の代わりに定めた手段)。`.github/workflows/` の変更なのでユーザーの承認を得てから行う (スライス 1j-3b)
- [x] 上がった成果物を人が展開し、`node serve.mjs` で開いて `(fact 10)` が動くことの確認。2026-10-12 に、PR #70 の preview の成果物で確かめた (スライス 1j-3b のマージ後)
- [x] リリース成果物の組み立て。`zig build dist` が ADR-0010 の一覧の全ターゲットを `ReleaseSafe` で作り、`tools/release/package.py` がアーカイブと `SHA256SUMS` を作って読み直す。`THIRD-PARTY-NOTICES.txt` と、リリースの形の [ADR-0034](adr/0034-release-shape.md) を含む。`full.yml` の `dist` ジョブがリハーサルとして走らせる。`.github/workflows/` の変更なのでユーザーの承認を得てから行う (スライス 1j-3a)
- [x] `full.yml` の `dist` ジョブが GitHub のランナー上で通ること(`python3` の有無、所要時間、キャッシュの挙動を含む)。PR を ready にしたときの実行と、`main` での手動起動で通った。測定値は [plans/0009-slice-1j-release-v0-1-0.md](plans/0009-slice-1j-release-v0-1-0.md) の「確かめた事実」の表にある (スライス 1j-3a)
- [x] リリースのワークフロー(`release.yml`)を足す。タグの push から、版の確認とスモークテストのあとに、下書きのリリースを作る。`.github/workflows/` の変更なのでユーザーの承認を得てから行う (スライス 1j-3c)
- [x] `release.yml` がタグの push で動き、下書きのリリースができること。最初のタグ v0.1.0 で、全手順が成功し、下書きができた([実行](https://github.com/suchi/sucheme-zig/actions/runs/38257497672)) (スライス 1j-4 のタグの push)

完了条件: 階乗の定義と呼び出しがネイティブとブラウザの両方で動く。ブラウザはローカルで開いたもので判定し、配置は行わない([ADR-0021](adr/0021-no-github-pages-defer-hosting.md))。100万回の末尾再帰が一定のメモリで完了する。エラーが未処理例外の経路で報告され、REPL が停止しない。リリース v0.1.0 を出す。

残していること: [design/open-questions.md](design/open-questions.md) の「段階を定めずに保留しているもの」の行。段階1までに決めるとしていた行は、段階1の終わりにそこへ移した。件数と内容をここに複製しない。

### 段階2: コア言語の完成

動的状態の機構と衛生的マクロとライブラリシステムを入れる。この3つは互いに依存するため同じ段階に置く。

- [x] 正確なGCの完成とルート管理規約の確立(範囲は [plans/0014-phase2-core-language.md](plans/0014-phase2-core-language.md) の合意を求める点の5。コアIRのヒープ化と弱いシンボル表は段階3) (スライス 2b。新しいヒープの型は、それを入れる各スライス)
- [x] 完全な `call/cc` と `dynamic-wind` (スライス 2e)
- [x] `values` と `call-with-values`、複数値のオブジェクト (スライス 2f)
- [x] 例外(`raise` `raise-continuable` `with-exception-handler` と条件オブジェクト) (スライス 2b・2d)
- [x] 動的点の単一リストと `handler_shift`([ADR-0016](adr/0016-exception-handler-as-dynamic-point.md)) (スライス 2d・2e・2g)
- [x] `make-parameter` と `parameterize`。動的点の3つめの利用者として同じ段階でそろえる (スライス 2g)
- [x] 衛生的マクロ展開器(`syntax-rules` `let-syntax` `letrec-syntax`) (スライス 2i から 2l)
- [x] マクロの展開のメモリを有界にする(展開の作業領域と節点を、ヒープの上限に計上する)。止まらないマクロの適用が、ヒープの上限を大きく超えて伸びていた。保証するのは1行の中の展開で、残りは下の「マクロの展開の有界化の残り」の項目にある([ADR-0031](adr/0031-gc-at-machine-step-boundaries.md) の 2026-10-13 のスライス 2k の追記と、2026-10-14 のスライス 2l の追記) (スライス 2l)
- [x] ライブラリシステム(`define-library` `import` `export` `begin` `cond-expand` `include` `include-library-declarations`)
- [x] ポートごとのケースフォールディング状態と `include-ci`。リーダの `#!fold-case` ディレクティブは段階5だが、ポートの状態と `include-ci` はここで実装する。機構がないまま `include-ci` を提供すると `include` に退化し、畳み込みを期待したファイルが未束縛識別子のエラーになる
- [x] 第1類(処理系がソースとして読む)のファイル経路をリゾルバに通す([design/frontend.md](design/frontend.md) のファイルを開く経路) (スライス 2n・2o)
- [x] 機械操作プリミティブ9個(`apply` `call/cc` `call-with-values` `values` `dynamic-wind` `with-exception-handler` `raise` `raise-continuable` `make-parameter`)。`eval` と `exit` は環境の値とプロセス文脈が必要なので段階5 (スライス 2c から 2g)
- [x] `define-record-type` の基盤(レコードとレコード型のプリミティブ)。スライス 2h
- [x] 可変個引数の `lambda`(`(lambda args ...)` と `(lambda (a . rest) ...)`、`define` の略記を含む)。スライス 2a

完了条件: [design/frontend.md](design/frontend.md) の衛生性の検証項目のうち、段階2で入力を書けるものがすべて通る。[design/runtime.md](design/runtime.md) のテストに含める事例のうち、段階2で入力を書けるものがすべて通る(書けない事例は、段階3と段階5の完了条件に移した。[plans/0014-phase2-core-language.md](plans/0014-phase2-core-language.md) の合意を求める点の9)。継続の多重起動と `dynamic-wind` の相互作用のテストが通る。`include-ci` が対象ファイルを畳み込んで読む。リリース v0.2.0 を出す。

衛生性の検証項目のうち2つは段階2では入力を書けない。`cond` のリテラル `else` の項目は `cond` が段階3の `lib/sucheme/derived.scm` で定義されるため、循環データの `quote` の項目はデータラベルの記法が段階5だからである。この2つは、それぞれ段階3と段階5の完了条件に含める。

残していること: [design/open-questions.md](design/open-questions.md) の「段階を定めずに保留しているもの」の行のうち、段階2の終わりに移したもの。段階2までに決めるとしていた行は、決めたものを設計文書に書いて消し、決めなかったものを移した。件数と内容をここに複製しない。

### 段階3: Schemeによる標準ライブラリ

- [x] リーダに `` ` `` `,` `,@` の略記を追加(`quasiquote` の定義に必要。文字リテラルはスライス 1h から読める)。スライス 3h。`'` と同じ形で `quasiquote` `unquote` `unquote-splicing` の形になり、データが続かないときの誤りは `'` と同じである。テストは `src/reader.zig` の単体テストと `tests/scheme/0240-reader-abbreviations.txt`
- [x] 文字列のプリミティブ(R7RS 6.7): `make-string` `string` `string-set!` `string-copy` `string-copy!` `string-fill!` `substring` `string-append` `string=?` `string<?` `string>?` `string<=?` `string>=?` `string->list` `list->string` と、ベクタとの変換の `string->vector` `vector->string`(スライス 3d)。大文字小文字を畳み込む手続き(`string-ci=?` `string-upcase` など)は、Unicode の表が入る段階4に置く。3d が入れた: 幅の変わる書き込み(`string-set!` `string-fill!` `string-copy!`)は、新しいバイト列を先に確保して差し替え、計上と ASCII の印を保つ。入力の大きさに比例して確保するもの(`make-string` `string-append` `list->string` `string->vector` `vector->string`)は、バイト列と要素の領域を、書く前に上限に照らして検査し、領域へ直接書く。`string->list` が作るペアは、個数に比例して1ステップの中で確保する(ADR-0031 の 2026-10-15 の追記(3)の「残るもの」と同じ種類で、GC は境目でしか走らない)。テストは `src/prim/string.zig` と `src/heap.zig` の単体テスト、`tests/scheme/0261-string-constants.txt` から `0266-string-limits.txt`、`tests/scheme-slow/0021-string-scale.txt`
- [x] リテラルの不変性([design/runtime.md](design/runtime.md) の「リテラルの不変性」)。`quote` したデータと自己評価するリテラルから到達できるペアと文字列とベクタ、および `symbol->string` の結果に不変の印を立て、書き込む手続きが断る。2026-10-16 に、基盤を 3d が入れる案を選んだ。3d が入れた: ヘッダの不変の印(`heap.isImmutable` と `heap.makeImmutable`)、リテラルを定数にする1か所(`Expander.constant`)での印の付与(`freeze.freezeGraph`)、`symbol->string` の印、共通の検査 `prim/immutable.zig` の `requireMutable`、それを呼ぶ `set-car!` `set-cdr!` `string-set!` `string-fill!` `string-copy!`(と、それを呼ぶ `list-set!`)。3e が、ベクタとバイトベクタの手続き(`vector-set!` `vector-fill!` `vector-copy!` `bytevector-u8-set!` `bytevector-copy!`)から同じ `requireMutable` を呼び、バイトベクタの型を `heap.isImmutable` と `heap.makeImmutable` と `freezeGraph` の対象に足す。`read-bytevector!` は段階5。3e が入れた: ベクタの `vector-set!` `vector-fill!` `vector-copy!` と、バイトベクタの `bytevector-u8-set!` `bytevector-copy!` が `requireMutable` を呼ぶ。テストは `tests/scheme/0285` から `0288`。ほかのテストは `tests/scheme/0260-literal-constants.txt` と `0261-string-constants.txt`
- [x] `!` で終わる手続きの一覧(runtime.md の「リテラルの不変性」の12個)を、検査にかける。スライス 3l が入れた: `tools/test-scheme` のランナーが、`tests/r7rs-required` の `!` で終わる名前(`set!` を除く)のうち束縛済みのものに、定数に書き込む呼び出しの表(`mutators`)があることと、その呼び出しが定数への書き込みを断ることを、`zig build test-scheme` のたびに検査する。表にない名前が束縛されると失敗する。文章の一覧と原文の抽出の一致を見る検査は、[ADR-0026](adr/0026-verify-facts-about-code-not-prose.md) の線引きに合わないので、束縛済みの手続きがコードの事実として定数を断ることを見る。`read-bytevector!` は段階5で束縛されたとき、表に足さないと失敗する。`list-set!` は Scheme で書いてあるため、断るのは内部の `set-car!` である(表の `refused_by`)
- [x] EOF の値、バイトベクタと約束の値(文字の値はスライス 1h で入った。EOF の値と約束の値はスライス 3f で、バイトベクタはスライス 3e で入った)。3e が入れた: ヒープの型 `Bytevector`(`#u8(...)` のリーダと印字、`equal?`、不変の印の対象)、`bytevector?` `make-bytevector` `bytevector` `bytevector-length` `bytevector-u8-ref` `bytevector-u8-set!` `bytevector-copy` `bytevector-copy!` `bytevector-append` `utf8->string` `string->utf8`。テストは `tests/scheme/0280` から `0284`、`tests/scheme-slow/0023-bytevector-vector-scale.txt`
- [x] 派生構文を `lib/sucheme/derived.scm` に `syntax-rules` で定義。仕組みと `when` `unless` はスライス 3a、`cond` `case` `and` `or` `let`(名前つきを含む)`let*` `letrec` `letrec*` `do` `quasiquote` はスライス 3h で入れた(テストは `tests/scheme/0241-derived-cond.txt` から `0248-derived-scale-small.txt` と `tests/scheme-slow/0021-derived-scale.txt`)。`define-record-type` `let-values` `let*-values` `define-values` `guard` `case-lambda` はスライス 3i で入れた(テストは `tests/scheme/0270-define-record-type.txt` から `0277-derived-scale-small.txt` と `tests/scheme-slow/0022-derived-scale-2.txt`)。`delay` と `delay-force` はスライス 3j で入れた(テストは `tests/scheme/0291-delay.txt`)。`delay-force` は R7RS 7.3 の定義どおり `%make-promise` に展開し、連鎖が一定の空間で終わることは 3f の `force` が保つ
- [x] リストと文字列とベクタの高階手続きを Scheme で実装。リストの `map` `for-each` はスライス 3g、`vector-map` `vector-for-each` `string-map` `string-for-each` はスライス 3j で入れた(`lib/sucheme/procedures.scm`。テストは `tests/scheme/0290-vector-string-higher-order.txt` と `tests/scheme-slow/0024-higher-order-and-delay-scale.txt`)。`vector-map` は専用のベクタに書いてから複製して返し、継続の再入で前の結果が書き換わらない。文字列の手続きは、リストに直して `map` と `for-each` に渡す
- [x] `(scheme base)` の骨格、`(scheme case-lambda)`、`(scheme cxr)`、`(scheme lazy)`。スライス 3k で `lib/scheme/` に入れた(テストは `tests/scheme/0292-scheme-libraries.txt`)。`(scheme base)` は実装のある必須識別子だけをエクスポートする。REPL の初期環境の切り替えは次の項目(3l)で行う
- [x] Web UI にサンプルと共有リンク(スライス 3n。サンプル6個と、URL フラグメントの共有リンク。リンクを開いても自動では実行しない。仕様の4点は、2026-10-19 に承認した。[design/platform-and-web.md](design/platform-and-web.md) の「段階ごとの範囲」)
- [x] 本体の先頭の `include` と `cond-expand` が持つ定義を、定義の並びとして展開する(R7RS 7.1.3、7.1.6、5.3.2、4.1.7、4.2.1)。本体の先頭の `begin`(定義を含むもの、空の `(begin)` を含む)は、スライス 3i が展開するようにした(`define-record-type` と `define-values` が本体で使えるために必要だった)。残りは、スライス 3p に割り当てた([plans/0016-phase3-scheme-stdlib.md](plans/0016-phase3-scheme-stdlib.md)) (スライス 3p-1。`(lambda () (cond-expand (r7rs (define x 1))) x)` と、定義を含むファイルの本体の先頭の `include` が動く。テストは `tests/scheme/0310-body-definitions.txt` と `src/sucheme.zig` の単体テスト)
- [x] ライブラリの表と `import` の作業領域を、ヒープの上限に計上するか、表を共有する形にする。今は、ライブラリごとのトップレベルの環境の表(インポートした名前の全部を持つ)が永続アリーナにあり、失敗した定義の表も残るので、約 100 KB の入力で上限(256 MiB)を超えるメモリを使いうる。入れ子の `prefix` の `import` も、1 行の中で計上されない量を確保する。2n のファイルの読み取りでは、リーダの作業領域も計上されない(上限は `max_file_bytes` の 1 MiB に下げて抑えた)。結果は正しい。2026-10-15 に、2m では直さず、受け入れた制約として扱うと判断した。直す時期は、段階3のコアIRと構文環境を GC ヒープに移すスライスと同時に決める([design/open-questions.md](design/open-questions.md) の「ライブラリの表と `import` の作業領域が、ヒープの上限の外にある」)。スライス 3o に割り当てた([plans/0016-phase3-scheme-stdlib.md](plans/0016-phase3-scheme-stdlib.md))。2026-10-20 に、表の複製を残して計上する案に決まった([ADR-0040](adr/0040-core-ir-in-the-gc-heap.md))。表と `import` の作業領域の計上は 3o-1、失敗した定義の表を手放すのは 3o-4 である([plans/0023-slice-3o-ir-to-gc-heap.md](plans/0023-slice-3o-ir-to-gc-heap.md))。3o-1 と 3o-4 で、この2つは済んだ。残るのは、リーダの作業領域である([design/open-questions.md](design/open-questions.md) の同じ行)。2026-10-23 に、リーダの作業領域の計上は段階5へ送った(承認した。段階5の節の項目)
- [x] マクロの展開の有界化の残り。(1) 入れ子の `lambda` を重ねる止まらないマクロは、構文環境の探索が深さに比例して重くなり、時間で終わらない(例: `(define-syntax f (syntax-rules () ((_) (lambda () (f)))))` の `(f)`)。環境の探索を深さに依存しない形にするか、展開の深さの上限を置く。(2) 失敗した展開の節点は行をまたいで残り、失敗を繰り返すと上限の外のメモリが増える。節点を GC ヒープへ移すときに外れる。経緯は [ADR-0031](adr/0031-gc-at-machine-step-boundaries.md) の 2026-10-14 のスライス 2l の追記にある。(1) はスライス 3p、(2) はスライス 3o に割り当てた([plans/0016-phase3-scheme-stdlib.md](plans/0016-phase3-scheme-stdlib.md))。(2) はスライス 3o-3 で外れた(失敗した展開の節点は次の GC で回収される。テストは `src/syntax/expand.zig` の単体テスト)。(1) はスライス 3p-2 で、展開器が作る構文環境の入れ子の深さ(環境の鎖の長さ)に上限(`src/syntax/expand.zig` の `max_depth`)を置き、超えたら実装制限の誤りにした。`lambda` の入れ子と、rib を持たない `let-syntax` の入れ子の両方を数える。例の `(f)` と、`let-syntax` を重ねる同じ形は、ReleaseSafe でどちらも約1秒で終わる(テストは `tests/scheme/0311-expansion-depth.txt`、`tests/scheme-slow/0025-expansion-depth-scale.txt`、`src/syntax/expand.zig` の単体テスト)
- [x] `let-syntax` と `letrec-syntax` の本体に `define` と `define-syntax` を置けるようにする(R7RS 4.3.1 の本体は定義を許す)。スライス 3p に割り当てた([plans/0016-phase3-scheme-stdlib.md](plans/0016-phase3-scheme-stdlib.md)) (スライス 3p-1。本体は自分の有効範囲を持ち、定義は本体の局所変数になる。外側の並びには繋ぎ込まない。[design/frontend.md](design/frontend.md) の展開器の節)
- [x] 整数の手続き(R7RS 6.2.6)のうち、数値塔を要らない `abs` `even?` `odd?` `zero?` `positive?` `negative?` `square` `gcd` `lcm` `floor/` `floor-quotient` `floor-remainder` `truncate/` `truncate-quotient` `truncate-remainder` を、Scheme の手続きとして `(scheme base)` に入れる。計画書 0016 の合意を求める点の2で段階3に入れると決まったが、スライスに割り当てられないまま残っていたので、2026-10-23 にスライス 3s に割り当てた([plans/0016-phase3-scheme-stdlib.md](plans/0016-phase3-scheme-stdlib.md)) (スライス 3s。`lib/sucheme/procedures.scm` に、`quotient` `remainder` `modulo` と比較の上に書いた。テストは `tests/scheme/0330-integer-procedures.txt`。不正確な数の扱いは段階4で足す)
- [x] REPL で解決した名前ごとに残る未束縛のセルの回収(または数の上限)。トップレベルで解決した未知の名前は、実行されなくても REPL 自身の未束縛のセルになり、GC ヒープの上限に計上され続ける([design/open-questions.md](design/open-questions.md))。スライス 3o に割り当てた([plans/0016-phase3-scheme-stdlib.md](plans/0016-phase3-scheme-stdlib.md)) (スライス 3o-5。トップレベルの表は、値の無い自分のセルを弱く持ち、コードが指していないものは GC の掃除の前に表から外れる。定義の途中のライブラリの表だけは、本体の終わりの未束縛の検査のために強く持つ。[plans/0023-slice-3o-ir-to-gc-heap.md](plans/0023-slice-3o-ir-to-gc-heap.md))
- [x] 準拠マトリクスの入力に、`lib/` のエクスポート節を足す。`lib/` のエクスポート節が実在するこの段階で入れる。段階1の最小版は、`tests/r7rs-required` の識別子をインタプリタが束縛しているかだけを見ている (スライス 3l。準拠マトリクスの入力を `lib/` のエクスポートに替えた。[plans/0016-phase3-scheme-stdlib.md](plans/0016-phase3-scheme-stdlib.md) の進捗の 3l の行)
- [x] `equal?` の循環したデータでの停止と、共有構造(同じ部分を何度も指すデータ)で比較回数が深さに対して指数に増える問題への対応(訪問済みの集合)。循環は、データの変更(`set-car!` など)が入ると作れるので、その最初のスライスと同時に要る。共有構造での指数時間は、変更が無くても Scheme から作れる(再現入力は計画書 0010 の `equal?` の注に書いた)。段階1では、この既知の制約を受け入れた(2026-10-12 に判断した)。`src/prim/equiv.zig` の `isEqual` の doc コメントが参照している。スライス 3b に割り当てた([plans/0016-phase3-scheme-stdlib.md](plans/0016-phase3-scheme-stdlib.md))(3b が訪問済みの集合を入れた: 番地の union-find で、循環したデータで止まり、共有構造の比較は節点の数に比例する時間で終わる。集合の確保はヒープの上限に計上する。テストは `tests/scheme/0211-equal-circular.txt`、`0212-equal-shared.txt`、`tests/scheme-slow/0018-equal-scale.txt`。3b の他の項目が終わるまで、チェックは入れない)。3b はマージ済みで(suchi/sucheme-zig#110)、`equal?` の項目はこれで済んだ。3b の複数値の項目に残るものは、その項目に書いてある
- [x] ファイルの実行(`sucheme prog.scm`)。R7RS 5.1 のプログラムは `import` で始まるので、`(scheme base)` ができてから入れる([plans/0014-phase2-core-language.md](plans/0014-phase2-core-language.md) の合意を求める点の6)。スライス 3m が入れた: `sucheme [-I <dir>]... <file>` が、REPL と同じ初期環境でファイルの式を先頭から評価する。式の値は出さない(`display` は段階5)。実行時エラーは stderr に `error: ...` を出して終了ステータス 1、読めないファイルは 66、ファイルの後ろの引数は 64(プログラムへの引数は段階5)。`import` で始まらないプログラムも動く。標準入力のプログラム(`-`)は 69 のまま。2026-10-19 に、この3点の仕様を決めた。テストは `src/main.zig` の単体テスト
- [x] シンボル表を弱い表にする。`string->symbol` が入るスライスで、シンボルの操作と同時に決める([plans/0014-phase2-core-language.md](plans/0014-phase2-core-language.md) の合意を求める点の5) (スライス 3c。3c が入れた: 表を `Heap` が持ち、マークが出会った ID に印を立て、スイープが印も固定も無い名前を、索引の削除、名前の解放、ID の再利用の順で手放す。名前の長さに比例する量は上限に計上する。GC が辿らない生の ID の所有者は、ルートに挙げた(束縛の表のキー、コードの定数のシンボル、局所変数の節点の名前、保留中のエクスポートの名前)。コアIRの節点がヒープに移るまで、節点の名前は `Context.code_roots` が持つ。テストは `src/symbol.zig`、`src/heap.zig`、`src/sucheme.zig` の単体テストと `tests/scheme/0220-string-symbol.txt`)
- [x] コアIRを GC ヒープに移し、`Context.code_roots` を要らなくする([plans/0014-phase2-core-language.md](plans/0014-phase2-core-language.md) の合意を求める点の5)。スライス 3c が、弱いシンボル表のために、シンボルの定数と局所の名前と保留中のエクスポート名を `code_roots` に挙げる項目を足した(セッションの終わりまで残る)。ヒープへ移すときに、まとめて外す([design/runtime.md](design/runtime.md) のインターン表の節) (スライス 3o-3。節点を `heap_types` に移し、機械のルートに制御を足し、`code_roots` を外した。保留中のエクスポート名はレジストリの `pending_names` が持つ。深いコードのマークが2乗に伸びないよう、マークのワークリストを満杯のときに伸ばす形にした。[ADR-0040](adr/0040-core-ir-in-the-gc-heap.md)、[plans/0023-slice-3o-ir-to-gc-heap.md](plans/0023-slice-3o-ir-to-gc-heap.md))
- [x] `(sucheme core)` を利用者から隠し、REPL の初期環境を `(scheme base)` などに替える(スライス 3l。[ADR-0039](adr/0039-standard-environment-installed-at-init.md)。標準環境の読み込みはヒープの上限に計上するので、小さすぎる上限は WASM で -7 になる)。段階2に書いた `(import (sucheme core))` を含むテストを書き換える。v0.2.0 のノートはこの名前の取り消しに触れていないので、段階3のリリースのノートに取り消しを書く([ADR-0037](adr/0037-core-library-exposed-in-stage-2.md) の 2026-10-15 の追記、[plans/0014-phase2-core-language.md](plans/0014-phase2-core-language.md) の合意を求める点の3)
- [x] `apply` の周回を、ステップの境目を通る形にする([ADR-0031](adr/0031-gc-at-machine-step-boundaries.md) の 2026-10-13 の追記)。今は、`apply` が並べ直した引数の鎖と、`apply` で `apply` を呼ぶ入れ子の周回が、1ステップの中で確保され、その間は GC が走らない。`set-car!` などが入る最初のスライスまでに要る。自分を指す引数のリストで、1ステップの中で終わらない周回が作れるようになるためである (スライス 3b。3b が入れた: 並べ直しを継続のフレーム `Kont.Step.spread` に持たせ、周回のたびに境目を通す。並べる量も、一定の個数ずつのステップに分ける。ルートの一覧は変わらない。テストは `src/machine.zig` の単体テストと `tests/scheme/0213-apply-rounds.txt`、`0214-apply-circular-arguments.txt`、`0217-apply-values-scale-small.txt`、`tests/scheme-slow/0019-apply-values-scale.txt`。リストの前の引数と余りを受けるクロージャの余りの引数のリストは、個数に比例する確保が1ステップに残る。下の複数値の項と同じ扱いで、ADR-0031 の 2026-10-15 の追記(3)に書いた)
- [x] 複数値の確保(`values` と継続の多値での起動の `Machine.valuesOf`、`call-with-values` の `Machine.receiverCall`)を、個数に比例する量を1ステップの中で確保しない形にする([ADR-0031](adr/0031-gc-at-machine-step-boundaries.md) の 2026-10-14 の追記のスライス 2f の項)。上の `apply` の項と同じ直し方で、同じスライスで扱える (スライス 3b。3b が入れた: `call-with-values` の受け手の引数の鎖を、複数値のオブジェクトが届いたとき、`apply` と同じフレームで一定の個数ずつ並べる。テストは `tests/scheme/0215-values-many.txt`、`0216-values-continuation.txt`、`0217-apply-values-scale-small.txt`、`tests/scheme-slow/0019-apply-values-scale.txt`。残り: `Machine.valuesOf` が作る複数値のオブジェクトの本体は、個数に比例するペイロード1つで、ステップに分けられない。確保の前に必要な量を境目で確かめる形か、表現の変更が要るので、ユーザーに諮る。3d から 3f の、入力に比例して確保するプリミティブと同じ種類である。そのため、チェックは入れない)。2026-10-23 に、残りのペイロードの扱いを段階6へ送った(承認した。ユーザーに諮る点は、これで済んだ。段階6の節の項目)

完了条件: `(scheme base)` のエクスポート一覧が揃い、未実装の識別子が準拠マトリクスに正しく表れる。衛生性の検証項目のうち `cond` のリテラル `else` の項目が通る。[design/runtime.md](design/runtime.md) の事例のうち、段階2で入力を書けなかったもの(容量0で `string->symbol` が成立し続ける事例と、`let` と `when` を使う複数値の事例の元の形)が通る。リリース v0.3.0 を出す。

この段階で未実装として表れてよいのは、後の段階の機能を必要とする識別子である。数値塔を必要とするもの(`/` `exact` `inexact` `sqrt` など)は段階4、ポートを引数に取るか返すもの(`read-char` `write-string` `open-input-string` など)は段階5である。どの族にも属さず後の段階にも割り当てられない識別子が残っていれば、それは [ADR-0006](adr/0006-library-system-and-scheme-level-stdlib.md) の族の一覧の漏れである。

残していること: [design/open-questions.md](design/open-questions.md) の「段階3までに決める」の行。件数と内容をここに複製しない。

### 段階4: 数値塔とUnicode

- [x] 浮動小数点数、bignum、ratnum、compnum(スライス 4d・4e・4f・4i。`eqv?` と `equal?` の値による比較は 4j)
- [x] `number->string` と `string->number` の全範囲(スライス 4a・4b・4e・4g-4。リーダの数の綴りは 4r)
- [x] リーダに基数接頭辞、正確性接頭辞、分数、小数、指数、`+inf.0` 系、複素数を追加(スライス 4r)
- [x] リーダが ASCII でない文字の識別子を読み、畳み込む読み手の畳み込みに Unicode の表を使う(スライス 4u4。テストは `tests/scheme/0740-unicode-identifiers.txt` と `tests/scheme/0741-unicode-fold-case.txt`。[plans/0014-phase2-core-language.md](plans/0014-phase2-core-language.md) の合意を求める点の8)。`full-unicode` フィーチャも 4u4 で足した
- [x] Unicode テーブルの生成ツールと生成結果(スライス 4u1・4u2。`tools/unicode-gen/`、`src/unicode/`。`zig build check-unicode` は、全コミットの検査に入れた)
- [x] `(scheme inexact)`(スライス 4h。12個の識別子が束縛される。テストは `tests/scheme/0460-inexact.txt`)
- [x] `(scheme complex)`(スライス 4i。6個の識別子が束縛される。テストは `tests/scheme/0470-complex.txt`)
- [x] `(scheme char)`(スライス 4u3。22個の識別子が束縛される。テストは `tests/scheme/0700-char-procedures.txt` と `tests/scheme/0720-string-case.txt`)
- [x] (スライス 4j。テストは `tests/scheme/0480-eq-eqv.txt`)`eq?` と `eqv?` が別の関数になるとき(浮動小数点数と bignum が入るとき)、`lib/sucheme/procedures.scm` の `memq` と `memv`、`assq` と `assv` の区別を固定するテストを足す。今は `eq?` と `eqv?` が同じ関数なので、入れ替えるミューテーションを検出するテストが書けない(スライス 3g のレビューの指摘)

完了条件: `exact-closed` `ratios` `exact-complex` `ieee-float` のフィーチャを真にできる。浮動小数点数のラウンドトリップ性テストが通る。リリース v0.4.0 を出す。

`full-unicode` は、Unicode テーブルを入れた場合に真になる。WASM のサイズが許容できず文字レパートリを ASCII に制限する退避案を採る場合は偽のままになる。判断は実測で行い、採る場合はユーザーの承認を得て ADR を書く(退避案は採らず、4u4 で `full-unicode` を真にした。表の大きさの許容基準は [design/open-questions.md](design/open-questions.md) の段階8の行)。したがって `full-unicode` を完了条件に含めない。

残していること: [design/open-questions.md](design/open-questions.md) の「段階4までに決める」の行は、いまは残っていない。Unicode の表の大きさの許容基準は、段階4の完了のとき(スライス 4z)に、同じファイルの「段階8までに決める」へ送った。段階4のスライスの後に残った、直していないものは、段階6の作業項目に「スライス未割り当て」として置いた。

### 段階5: ポートと入出力

- [x] テキストポートとバイナリポート、文字列ポート、バイトベクタポート、ファイルポート([plans/0019-phase5-ports-and-io.md](plans/0019-phase5-ports-and-io.md) の 5g、5h、5i、5k。ポートの型の骨格は 5g で入れた)
- [x] 第2類(利用者プログラムのファイル入出力)の経路を同じリゾルバに通す。探索ルートの制約はかけず、失敗は `file-error` で報告する。スライス 5k([design/frontend.md](design/frontend.md) の「現状(スライス 5k)」)
- [x] リーダの完全化(データラベル、ブロックコメント、`#;`、縦棒識別子、`#!fold-case` と `#!no-fold-case` ディレクティブ、文字列の行継続)。`#u8` と16進エスケープは、段階3までに入った([plans/0019-phase5-ports-and-io.md](plans/0019-phase5-ports-and-io.md) の 5a から 5c。3つともマージ済み)
- [x] リーダの位置情報の副表([design/frontend.md](design/frontend.md) の位置情報)。リーダの完全化と同じ段階に置く([plans/0014-phase2-core-language.md](plans/0014-phase2-core-language.md))。スライス 5d([plans/0019-phase5-ports-and-io.md](plans/0019-phase5-ports-and-io.md))。展開時の誤りに、ファイルと行と桁を前置する
- [x] 位置情報の残り(1): ライブラリのファイルと、ライブラリの宣言(`include` など)が読むファイルの位置の記録([design/frontend.md](design/frontend.md) の「現状(スライス 5d)」)。スライス 5s([plans/0019-phase5-ports-and-io.md](plans/0019-phase5-ports-and-io.md) の「位置情報の残りの割り当て」)
- [x] `write` と `write-shared` と `write-simple`(循環構造のデータラベル)。スライス 5j([plans/0019-phase5-ports-and-io.md](plans/0019-phase5-ports-and-io.md))
- [x] 機械操作プリミティブの残り(`eval` `exit`)と `eval` 用の環境の値。`eval` が入るときに、`Expander.constant` が EOF の値と約束を定数として扱う分岐(`src/syntax/expand.zig`)を、Scheme から通すテストを足す(3f のレビューで、Scheme のソースにこれらの値が入る経路が無いため、この分岐を壊してもテストが落ちないと分かった)。スライス 5m(`exit`)と 5o(`eval`、環境の値、`tests/scheme/0680-eval.txt` の定数の分岐のテスト)
- [x] `(scheme file)` `(scheme read)` `(scheme write)` `(scheme load)` `(scheme eval)` `(scheme repl)` `(scheme process-context)` `(scheme time)` `(scheme r5rs)`。スライス 5i から 5q([plans/0019-phase5-ports-and-io.md](plans/0019-phase5-ports-and-io.md))。`(scheme load)` は 5p、`(scheme r5rs)` は 5q
- [x] ネイティブの `current-error-port` を、標準出力と分けて標準エラーに書く。5i では、標準出力と同じ書き先に書く(既知の制限。[plans/0019-phase5-ports-and-io.md](plans/0019-phase5-ports-and-io.md) の 5i の中身)。WASM は段階5では分けない(同じ計画書の「ホスト側のインポートの設計」)。スライス 5t(`Interpreter` の `console_err` の欄と `Console.error_sink`。同じ計画書の「5t で決めたこと」。テストは `src/main.zig` と `src/prim/port.zig` の単体テスト)

完了条件: 循環リストの `write` がデータラベル付きで出力される。`#!fold-case` ディレクティブが入力の途中で有効になる。衛生性の検証項目のうち循環データの `quote` の項目が通る。[design/runtime.md](design/runtime.md) の例外の節の事例12(`exit` と `dynamic-wind`)が通る。R7RS 付録Aのライブラリすべてが読み込める。リリース v0.5.0 を出す。

残していること: [design/open-questions.md](design/open-questions.md) の「段階5までに決める」の行。件数と内容をここに複製しない。

### 段階6: 準拠検証

- [x] `(chibi test)` 互換の最小実装
- [x] `r7rs-tests.scm` の取り込みと実行
- [x] 準拠マトリクスに、準拠スイート(`r7rs-tests.scm`)の結果の表を足す。`(scheme r5rs)` の再エクスポートによる識別子の重複は、この表を足すときに解く(スライス 6f。結果は節ごとに出るので、列でなく別の表にした。重複は、表を分けずに注記で示すと決めた)
- [x] ファジングの入力コーパスの拡充と、見つかった不具合の解消([計画書 0025](plans/0025-fuzzing-the-evaluator.md)。スライス 6i-1 から 6i-3。評価器の対象を足し、リーダの初期入力を拡充した。6i-2 の手元の実行と `fuzz.yml` の手動起動では、失敗する入力は見つからなかった)
- [ ] パラメータの読み出しは、動的点の列の長さに比例して遅くなる(毎段、別のパラメータを `parameterize` する深い再帰で、束縛していないパラメータを読むと、深さの2乗になる)。結果は正しく、メモリは有界である。パラメータごとの束縛の索引を持つかどうかは、実際のプログラムで読み出しが支配的になったときに決める([design/open-questions.md](design/open-questions.md) の「パラメータの読み出しの費用」)。受け入れた制約として残している([plans/0016-phase3-scheme-stdlib.md](plans/0016-phase3-scheme-stdlib.md) の合意を求める点の6。2026-10-16 に承認した)。段階3から送った(2026-10-23 に承認した)。準拠テストの後の性能の見直しと同じ時期に見る。段階6の外へ送った。送り先は [design/open-questions.md](design/open-questions.md) の「パラメータの読み出しの費用」の行(段階を定めない保留)で、受け入れた制約のまま残す(2026-11-04 に承認した。[計画書 0028](plans/0028-phase6-conformance.md) の「未割り当ての項目の行き先」)。2026-12-13 に、見通しの段階15(性能)に置いた(下の「段階12以降の見通し」の節。順序は計画書 0034 の決定7)
- [x] 複数値のオブジェクトの本体(`Machine.valuesOf` が作る、個数に比例するペイロード)を、1ステップの中で個数に比例する量を確保しない形にする。確保の前に必要な量を境目で確かめる形か、表現の変更が要る。確かめる形で閉じた(スライス 6o)([ADR-0031](adr/0031-gc-at-machine-step-boundaries.md) の 2026-10-15 の追記(3))。段階3のスライス 3b が `call-with-values` の受け手の並べ方を直した残りである。段階3から送った(2026-10-23 に承認した)。スライス 6o に割り当てた(2026-11-04 に合意。[計画書 0028](plans/0028-phase6-conformance.md) の「未割り当ての項目の行き先」)
- [x] マクロが導入したトップレベルの `define` と `define-syntax` を、衛生的にする。段階13のスライス 13b で直した([ADR-0065](adr/0065-hygienic-top-level-definitions-from-macros.md)。別名そのものを最上位の表の副表に束縛する)。以下は直す前の記録である。名前が別名なら、元のシンボルの名前を REPL の表に束縛するので、マクロが導入したトップレベルの定義が、利用側の同じ綴りのトップレベルの変数を書き換える(例は [design/frontend.md](design/frontend.md) の解決規則の節)。v0.2.0 に既知の制限として入れた(2026-10-15 に判断した)。経緯は [design/open-questions.md](design/open-questions.md) の「マクロが導入した名前のトップレベルの定義」の行にあった(13b で決まったので、同ファイルの記録の規約に従って行を消した)。段階3でスライス 3q に割り当てたが、2026-10-22 に段階6へ送った(判断した。[plans/0016-phase3-scheme-stdlib.md](plans/0016-phase3-scheme-stdlib.md) の合意を求める点の5)。v0.3.0 にも既知の制限として入れ、リリースノートに書く(スライス 3r)。衛生的にするには、識別子の解決の最終段の前に、トップレベルの表を別名そのもので引く段を足すことになり、[ADR-0019](adr/0019-denotations-and-identifier-resolution.md) の解決規則を変える。計画書 0016 の「範囲を狭める線」は、この場合に段階6へ送ると定めていた。R7RS 4.3 は、トップレベルの変数の定義が束縛を導入するかどうかを、実装に委ねている(原文で確かめた)。段階6の準拠検証で必要になったときに、新しい ADR とともに直す。段階6では直さず、v1.0.0 にも既知の制限として入れる。段階6の外へ送り、[design/open-questions.md](design/open-questions.md) の「マクロが導入した名前のトップレベルの定義」の行(段階を定めない保留)へ寄せた(2026-11-04 に承認した。[計画書 0028](plans/0028-phase6-conformance.md) の「未割り当ての項目の行き先」)。2026-12-13 に、見通しの段階13(言語の残り)に置いた(下の「段階12以降の見通し」の節。順序は計画書 0034 の決定7)
- [x] `environment`(と `scheme-report-environment`、`null-environment`)を繰り返し呼んでも、常駐のメモリが一定に収まるようにする。以前は繰り返し呼ぶと常駐のメモリが伸び、ヒープの上限で止まらなかった(5q の独立査読で見つかった)。査読の推測(表が圧力に数えられていない)は、5u の着手時の確認で外れた。計上は一定で、伸びは `smp_allocator` を裏にしたときの RSS の伸びである(機序の仮説は未確認。事実と実験は計画書 0019 の同じ節にある)。`Heap.residentAllocator` の 4096 バイト以上の確保を `page_allocator` に回して直した(スライス 5u の PR。マージで完了)。スライス 5u に割り当てた([plans/0019-phase5-ports-and-io.md](plans/0019-phase5-ports-and-io.md) の「環境の表の GC の圧力の割り当て」)。段階5の作業項目に置いていたが、2026-11-02 に v0.5.0 の前提から外して v0.5.0 の後に送ったので、ここに移した(スライス 5t の PR)。v0.4.0 と v0.5.0 のリリースノートに、既知の制限として書く。[計画書 0028](plans/0028-phase6-conformance.md) で、5u のまま v1.0.0 の前提に入れた(2026-11-04 に合意)
- [x] プリンタが、リーダの読める ASCII でない識別子(`λ` など)を縦棒なしで書く。いまは縦棒で囲んで書き、読み戻すと同じシンボルになる。`src/printer.zig` の判定を、リーダの `readsAsIdentifier` に替える形になる([plans/0018-phase4-numeric-tower-unicode.md](plans/0018-phase4-numeric-tower-unicode.md) の「次にやること」の、4u4 のあとに残るもの(1))。段階4の完了のとき(スライス 4z)に段階6へ置いた。スライス 6q に割り当てた(2026-11-04 に合意。[計画書 0028](plans/0028-phase6-conformance.md) の「未割り当ての項目の行き先」)
- [x] `#!fold-case` の畳み込みを、R7RS 2.1 の文言どおりの完全な畳み込みにするかを決める。いまは単純な畳み込みで、`ß` が残る(2026-10-31 に、単純な畳み込みのままにすると決めた。同じ計画書の 4u4 の行)。準拠検証で必要になったときに直す。段階4の完了のとき(スライス 4z)に段階6へ置いた。決めたこと: 2026-10-31 の決定(単純な畳み込み)を正とし、完全な畳み込みにはしない(2026-11-04 に承認した。[計画書 0028](plans/0028-phase6-conformance.md) の「未割り当ての項目の行き先」)
- [x] `src/num/power.zig` の `exptComplexByFloat` の `!std.math.isFinite(y)` のガードは、前の2つの条件のために到達しない。外して簡素にする(同じ計画書の「次にやること」の、複素数のテスト強化のミューテーション査読の記録(1))。段階4の完了のとき(スライス 4z)に段階6へ置いた。スライス 6l に含め、6l で外した(2026-11-04 に合意。[計画書 0028](plans/0028-phase6-conformance.md) の「未割り当ての項目の行き先」)
- [x] 位置情報の残り(2): コアIRの節点への位置の複写と、実行時の誤りへの位置の表示。L7 の「エラー位置の表示」の計画書で割り当てる([plans/0017-parallel-lanes.md](plans/0017-parallel-lanes.md))。段階5の作業項目に置いていたが、段階5の完了のとき(スライス 5r)にここへ移した。v0.5.0 のリリースノートに、既知の制限として書く。段階8へ送った。L7 の「エラー位置の表示」の計画書で割り当てる(2026-11-04 に承認した。[計画書 0028](plans/0028-phase6-conformance.md) の「未割り当ての項目の行き先」)
- [x] ファイルを読むときのリーダの作業領域(未閉じの括弧ごとの枠)を、ヒープの上限に計上する。今は計上の外にあり、ファイルの大きさの上限(`max_file_bytes` の 1 MiB)で最悪の場合を抑えている([design/open-questions.md](design/open-questions.md) の「ライブラリの表と `import` の作業領域が、ヒープの上限の外にある」)。段階3から送った(2026-10-23 に承認した)。段階5の完了のとき(スライス 5r)に、段階5からここへ移した。スライス 6p に割り当てた(2026-11-04 に合意。[計画書 0028](plans/0028-phase6-conformance.md) の「未割り当ての項目の行き先」)
- [x] REPL のソースの読み取りに、`#!fold-case` の状態を残す。`Interpreter` が畳み込みの状態を持ち、`evalPrint` のたびに `Reader` へ渡して書き戻す形になる。今は `evalPrint` が呼び出しごとに新しい `Reader` を作るので、REPL では、ディレクティブが次の行に効かない(1回の `evalPrint` で全体を読むファイルの実行では効く)。R7RS 2.1 は、ディレクティブが同じポートから読む後続のデータに効くとする。計画書 0019 の 5a の行は、入力をまたいで残すのを 5i と 5l に予定していたが、5l は `read` のポートだけに入れ、REPL のソースの読み取りは、どのスライスにも割り当てられていなかった。段階5の完了の監査(スライス 5r)で見つかった。v0.5.0 のリリースノートに、既知の制限として書く。スライス 6r に割り当てた(2026-11-04 に合意。[計画書 0028](plans/0028-phase6-conformance.md) の「未割り当ての項目の行き先」)
- [x] 不合格項目の issue 化と解消(issue 化はスライス 6g で済んだ。レーンごとの issue は [計画書 0020](plans/0020-conformance-harness-early.md) の進捗の表にある。解消は各レーンで行う。残りの解消は [計画書 0028](plans/0028-phase6-conformance.md) のスライス 6j から 6n)
- [x] `tests/vendor/README.md` の作成。[ADR-0013](adr/0013-testing-strategy-and-conformance-suite.md) の記録項目に加えて、`LICENSE` がこのディレクトリを覆わないことを明記する([ADR-0022](adr/0022-unlicensed-proprietary.md))
- [x] BSD 3条項の第3条項(名前の宣伝利用)について、出典として述べることと推奨として用いることの線を引く新ADRの作成([ADR-0022](adr/0022-unlicensed-proprietary.md))。記録形式が2つ併存することを定める件も同じ ADR で扱う。[ADR-0041](adr/0041-bsd-name-clause-attribution-not-endorsement.md) で決めた

完了条件: 準拠マトリクスに `r7rs-tests.scm` の結果の表があり、その不合格項目がゼロか、残りすべてに根拠が記録されている。リリース v1.0.0 を出す。[ADR-0010](adr/0010-ci-cd-and-release-strategy.md) が「段階ごとにマイナーバージョンを上げる」としているが、R7RS 準拠の達成を v1.0.0 とする規則が優先する。

残していること: [design/open-questions.md](design/open-questions.md) の「段階を定めずに保留しているもの」のうち、性能測定を根拠にする行。

### 段階7: REPLの編集機能

- [x] 行編集の実装方式の決定。Zig で自前に作り、最小の核から先に組み込む([ADR-0049](adr/0049-line-editor-in-zig-minimal-core-first.md)。計画書 [0021](plans/0021-stage7-8-early-parts.md))
- [x] 最小の核: POSIX の生モード、キー列の解読、編集バッファ、キルリングと取り消し、記憶上の履歴、単一行の再描画、REPL への組み込み。Emacs の標準のキー割り当てを含む(スライス 7h、7a、7f、7b、7c、7d、7g、7j。Windows では `dumb` のまま)
- [x] 核のあとの Emacs バインディング、複数行編集、履歴、括弧の対応表示、Windows の生モード。括弧の対応表示(スライス 7e)、複数行の編集と再描画(7m)、履歴のファイルへの保存(7n)、Windows の生モード(7i)。識別子の補完(7k)は、段階7から外した(下の「段階7の後続の作業」。[ADR-0051](adr/0051-narrow-stage-7-and-release-v1-1-0.md))
- [x] REPL の継続行の判定を、保留を毎行読み直す方式から、読み取りの状態を保って続きから読む方式(差分読み取り)に替える項目(スライス 7l)は、段階7から外した(下の「段階7の後続の作業」。[ADR-0051](adr/0051-narrow-stage-7-and-release-v1-1-0.md))。v1.1.0 は、保留の全体を毎行読み直す方式のまま出す。費用が保留の大きさの2乗に比例する制約は、v1.0.0 から続いており、リリースノートの既知の制限に書く

完了条件: 要件どおりの編集操作ができる。ここでいう編集操作は、補完と差分読み取りを除く。リリースを出す作業は、完了条件に含めない。リリース v1.1.0 は、2026-11-21 14:22 JST に公開した(準備は、スライス 7z の PR。[plans/0021-stage7-8-early-parts.md](plans/0021-stage7-8-early-parts.md) の進捗の表)。

残していること: 「段階7の後続の作業」の節に示した、段階9へ移した項目。

### 段階7の後続の作業

段階7から外した項目と、段階7のスライスの割り当てのまま、どの段階にも属していなかった項目は、段階9へ移した(2026-11-29。[ADR-0051](adr/0051-narrow-stage-7-and-release-v1-1-0.md) の将来の見直し条件に従い、段階に割り当てた)。項目と割り当ては、下の「段階9」の節にある。スライスの内容は [plans/0021-stage7-8-early-parts.md](plans/0021-stage7-8-early-parts.md) と [plans/0031-phase9-stage7-followups.md](plans/0031-phase9-stage7-followups.md) が正である。

### 段階8: Web UIの本格化

計画書は [plans/0030-phase8-web-ui.md](plans/0030-phase8-web-ui.md) である(合意済み。下の項目とスライスの対応は、計画書の「割り当ての一覧」にある)。

- [x] `read` による対話
- [x] エラー位置の表示と処理の中断。段階6から、位置情報の残り(2)(コアIRの節点への位置の複写と、実行時の誤りへの位置の表示)を送った(2026-11-04 に承認した。[計画書 0028](plans/0028-phase6-conformance.md))
- [x] 編集の補助とサンプルの充実
- [x] Web UI の配置先の選定と配置。GitHub Pages(GitHub Actions による配置)に決め([ADR-0056](adr/0056-deploy-web-ui-to-github-pages.md)。[ADR-0021](adr/0021-no-github-pages-defer-hosting.md)を置き換えた)、`https://suchi.github.io/sucheme-zig/` に配置した(スライス 8h-1、8h-2)。更新は、リリースの公開と手動の起動でだけ行う。Unicode の表を含む WASM の大きさの許容基準は、gzip の転送量で 2 MiB の上限(仮の値)に決めた([計画書 0030](plans/0030-phase8-web-ui.md) の決定4。残る未確定事項は [design/open-questions.md](design/open-questions.md))

- [x] リリース v1.2.0(スライス 8z)。準備(版、リリースノート、利用者向けの文書、見積りと実績)は、8z の PR で書いた。タグの push とリリースの公開は、ユーザーが行い、2026-11-24 12:55 JST に公開された

完了条件: ブラウザで R7RS のサンプルが一通り動く。配置した URL でも動く。リリース v1.2.0 を出す。

残していること: [design/open-questions.md](design/open-questions.md) の「段階8までに決める」の行。件数と内容をここに複製しない。段階9は、段階7の後続の作業をまとめた段階である(下の「段階9」の節)。段階8に含めないと決めたもの(2026-11-21。[計画書 0030](plans/0030-phase8-web-ui.md) の決定7と8): ネイティブの REPL の「評価だけを止める Ctrl-C」(段階9へ送った)と、ブラウザの自動テストの CI への導入。

### 段階9: 段階7の後続の作業の完了

計画書は [plans/0031-phase9-stage7-followups.md](plans/0031-phase9-stage7-followups.md) である(合意済み、2026-11-29。決定10点。ユーザーが勧める案を選ぶ委任で答えたもので、委任のもとの決定である)。段階7から外した項目と、割り当てのなかった項目を、1つの段階にまとめた。リリースは v1.3.0 を想定する(計画書の決定9)。

- [x] 識別子の補完(スライス 9b-1、9b-2。旧 7k)。Tab で、最上位で束縛された名前から補完する。共通の接頭辞まで補い、2回目の Tab で一覧を出す。束縛名を列挙する API(L0 の `src/sucheme.zig`)を足す
- [x] REPL の継続行の差分読み取り(スライス 9f-1、9f-2。旧 7l)。継続のたびに保留の全体を読み直すので、費用が保留の大きさの2乗に比例した。保留の上限(64 KiB)は下げない。9f-1 で、再現の所要時間と方式の変更の大きさを調べ([review/stage9-slice-9f-1.md](review/stage9-slice-9f-1.md))、9f-2 で実装した(`src/reader.zig` の `Incremental`。判定は `isIncomplete` と同じで、判定表と乱数のテストが照合する)。残る制約: 閉じていない文字列、ブロックコメント、縦棒の識別子が保留の大半を占める入力では、そのトークンの先頭から読み直すので、2乗が残る。`rich` の端末での確認は、9y の観点に足した。再現の仕方: 閉じ忘れの `define` を1つ含み、正しい `define` を多数並べた、上限(64 KiB)に近い入力を REPL に貼り、所要時間を測る。数値は環境で変わるので、ここには書かず、着手するときに測り直す。L2 が所有する `src/reader.zig` に及ぶ
- [x] 端末の高さを超える描画(スライス 9c-1、9c-2。旧 7o)。描画が端末の高さを超えると、再描画のたびに、画面の外へ出た行が重複して残る。カーソルを含む窓だけを描き、確定のときに全体を一度だけ描く
- [x] 貼り付けの描画の畳み込み(スライス 9d。旧 7p)。複数行の貼り付けで、描画の出力量が入力の長さの2乗で増える。括弧つき貼り付けを有効にし、貼り付けの間は描かない。複数の式を貼ると、次の `Enter` でまとめて評価される
- [x] 文字幅の表の差し替え(スライス 9a-1、9a-2。旧 7f の残り)。`EastAsianWidth.txt` を取り込み、表を引く実装に替えた。上下の移動の列も、表示の桁にした。絵文字の組み合わせ(ZWJ の並び、異体字セレクタ)は扱わない(決定2)
- [x] 評価だけを止める Ctrl-C(スライス 9e-1、9e-2)。評価の間の Ctrl-C は、sucheme を終え、それまでの定義が失われる。ADR-0053 の割り込みの印を使い、対話の REPL で、評価だけを捨てる(定義は残す)
- [ ] Windows と macOS の実機での確認の残り(スライス 9y。ユーザーが行う)。Windows の終了時のモードの復元、日本語の入力と表示、旧来のコンソールでの見え方。macOS の実機での確認は未実施である。完了条件に入れず、確認できた範囲と、できていない範囲を、リリースノートの既知の制限に書く
- [x] 開始(スライス 9s。版を `1.3.0-dev` に進める PR と、`current_stage` を 9 に上げる PR)
- [x] リリース v1.3.0(スライス 9z)。準備(版、リリースノート、利用者向けの文書、見積りと実績、運用の記録)は、9z の PR で書いた。タグの push とリリースの公開は、ユーザーが行い、2026-12-02 20:33 JST に公開された

完了条件: 上の項目が、計画書のスライスの完了条件を満たす(差分読み取りは、調査の結果で実装を外したときは、調査の記録が残り、項目が後続の作業に戻っていること)。利用者向けの文書が実装と一致する。リリース v1.3.0 を出す(公開はユーザーが行う)。Windows と macOS の実機の確認は、完了条件に含めない。

残していること: Windows と macOS の実機で確認できなかった範囲。差分読み取りの実装(9f-2)を外したときの、その項目。

### 段階10以降の見通し: 端末の画面と、表示の層

計画書は [plans/0032-phase10-tui-and-presentation-layers.md](plans/0032-phase10-tui-and-presentation-layers.md) である。2026-12-02 に合意された(決定7点。ユーザーが勧める案を選ぶ委任で答えたもので、委任のもとの決定である)。段階10だけが計画の対象で、11 以降は、方向を示す見通しである(各段階の計画書は、その段階の直前に書く)。

方針: 表示の層とコアを分け、表示の層はコアの入口(`Session`)だけを通して使う。端末の画面(TUI)から始め、エディタ、デバッガ、複数の OS 向けの GUI へ広げる。

- [x] 段階10: TUI の最初の版(`Session` の切り出し、画面の分割、評価の履歴、束縛名の一覧、エラーの位置)。リリース v1.4.0。スライス 10s、10a から 10e は main に入った(進捗は計画書 0032 の表)。リリースの準備(版、リリースノート、利用者向けの文書、見積りと実績、運用の記録)は、10z の PR で書いた。タグの push とリリースの公開は、ユーザーが行い、2026-12-07 17:44 JST に公開された(先行版 v1.4.0-pre.1 は、同日 16:28 JST に公開された)。Windows と macOS の実機での確認は、完了条件に入れず(計画書 0032 の決定5)、実際の端末の画面での目視をしていないことと合わせて、リリースノートの既知の制限に書いた
- [x] 段階10の未確認の項目(スライス 10b のレビューで見つけた、コードを読んだ範囲の指摘で、実行では確かめていない。段階11のスライス 11f に割り当てた。計画書 0033 の決定8)。11f で、3つとも、修正前に落ちる試験を書いてから直した。Windows の2つは、実機では確かめていない(決定9):
  - 評価の間(端末は元の設定で、`ISIG` が有効)の `Ctrl-Z`(`SIGTSTP`)で、代替画面とスクロール領域のまま停止しうる
  - `term_windows.zig` の `waitReadable` が `WAIT_FAILED` で偽を返し、`line_reader.zig` の待ちのループが、待ち時間なしで回りうる(POSIX は、待ちの失敗で真を返す)
  - 読み取りの間の panic とコンソールの終了イベントでの、Windows の出力のモードの復元([ADR-0060](adr/0060-alternate-screen-owned-apart-from-raw-mode.md) の決定3。`restoreActive` が、VT が有効なモードを戻す)
- [x] 誤りの位置が付かないものを減らす(10e の調査で分かった範囲): 未束縛の変数の参照(変数参照の節点に位置が無い)、`apply` と `for-each` などの手続きを経由して起きたプリミティブの誤り、リーダの誤り。前の二つは展開器と IR の節点の変更になり(Node の大きさが増える)、段階8の決定5が採らなかった案にあたる。リーダの誤りは、読み取りの失敗に位置を持たせる変更になる。リーダの誤りは、段階11のスライス 11g に割り当てた(計画書 0033 の決定8)。11g で、リーダの誤りの位置を `Session.diagnosticPlace` が返すようにした(エディタの誤りへの移動で使う。REPL と入力欄の `^` は、説明の文面と `diagnosticAt` を変えないので、出ないまま)。前の二つは、スライス未割り当てのまま残す。2026-12-13 に、前の二つを、見通しの段階13(言語の残り)に置いた(下の「段階12以降の見通し」の節。段階12には入れない。計画書 0034 の決定6)。未束縛の変数の参照は、段階13のスライス 13c で位置を持たせた(節点の大きさは変わらなかった。[ADR-0066](adr/0066-unbound-variable-spots.md))。経由した誤りは、13d で、利用者が書いた呼び出しの位置を出すようにした([ADR-0067](adr/0067-spot-marks-for-procedures-without-places.md))
- [x] 段階11: ファイルを編集して評価できる統合環境(TUI のエディタの最初の版)。リリース v1.5.0。計画書は [plans/0033-phase11-editor.md](plans/0033-phase11-editor.md) で、2026-12-11 に合意された(決定 10 点。ユーザーが勧める案を選ぶ委任で答えたもので、委任のもとの決定である)。スライスごとの完了条件と担当は、計画書のスライスの表にある。v1.5.0 は、2026-12-13 12:19 JST に公開された(先行版は出していない)。Windows と macOS の実機での確認は、完了条件に入れず(決定9)、実際の端末の画面での目視をしていないことと合わせて、リリースノートの既知の制限に書いた
  - [x] ADR: `Session` の位置の入口(決定6)と、編集のバッファの形(決定3)。[ADR-0061](adr/0061-session-eval-origin-and-editor-buffer.md)
  - [x] 11s: 版を `1.5.0-dev` に、`current_stage` を 11 にする
  - [x] 11a: `Session` に、名前と始まりの位置を受け取る評価と、誤りの位置を名前つきの値で返す問い合わせを足す。既存の診断の文面と `Outcome` の形は変えない(決定6)。`Session.evalFrom` と `Session.diagnosticPlace`
  - [x] 11b: 編集のバッファ(行編集のバッファの流用。1 MiB での1打鍵の時間を測り、1 ミリ秒を超えたらギャップバッファに替える。決定3)と、縦のスクロールを持つ欄の描画、Emacs 風の編集のキー(決定2)、タブの描画(決定7)
  - [x] 11c: ファイルの読み込みの検査と保存、変更の印(純粋な部品)。無いファイルは空で開き、保存で作る(決定1)。UTF-8 だけを開き、行の終わりと最後の改行を保存で戻す。混ざった行の終わりは開かない。保存は一時ファイルと改名(決定7)
  - [x] 11d: 上に編集の欄、下に履歴の欄と入力欄。欄の間の移動は `Ctrl-X o`(決定2)。`--tui <file>` で開き(決定1)、保存のキーと、保存せずに終わるときの確認を足す
  - [x] 11e: ファイルの全体とカーソルの最上位の式の評価を、REPL と同じ `Session` で行い(決定4、決定5)、誤りの位置へ移る(決定6)
  - [x] 11f: 上の「段階10の未確認の項目」の3つ(決定8)
  - [x] 11g: リーダの誤りの位置(決定8)。`Reader.failedAt` の位置を `Session.diagnosticPlace` が返す(説明の文面と `diagnosticAt` は変えない)
  - [x] 11z: v1.5.0 の準備(決定10)。Windows と macOS の実機の確認は完了条件に入れず、確認の範囲を既知の制限に書く(決定9)。準備(版、リリースノート、利用者向けの文書、見積りと実績、運用の記録)は、11z の PR で書いた。先行版は出していない。タグの push とリリースの公開は、ユーザーが行い、2026-12-13 12:19 JST に公開された

### 段階12以降の見通し: TUI の実用化、言語の残り、数の演算、性能、デバッガ、GUI

計画書は [plans/0034-phase12-tui-for-daily-use.md](plans/0034-phase12-tui-for-daily-use.md) で、2026-12-13 に合意された(決定 7 点。ユーザーが勧める案を選ぶ委任で答えたもので、委任のもとの決定である)。計画の対象は段階12のスライスと、見通しの順序(決定7)で、13 以降は方向を示す見通しである。下の番号は、決定7の順で付けた番号である。開始のスライス 12s で、それまで段階12と段階13の番号で置いていたデバッガと GUI の見通しを、段階16と段階17へ動かした。各項目の現状(再現する入力と、確かめた測定)は、計画書 0034 の「解こうとしている問題」と「段階13以降の見通し」にある。

- [x] 段階12: TUI を日常の編集と評価に使える状態にする。リリース v1.6.0 を想定する。スライスごとの完了条件と担当は、計画書 0034 のスライスの表にある。色付けと範囲の選択は含めない(決定1)。v1.6.0 は、2026-12-18 18:49 JST に公開された(先行版は出していない)。12y の人による確認は、完了条件から外して v1.6.0 のあとに回した(決定5の改め)ので、下の 12y の項目は未チェックのまま残る
  - [x] 12s: 版を `1.6.0-dev` に、`current_stage` を 12 にし、roadmap の段階の番号を決定7の順に付け直す
  - [x] 12a: 評価の間の描き直し。`Session` に評価の区切りごとに呼び出し側へ戻る口を足し、一定の時間ごとに出力を履歴の欄に足して描き直す(決定2)。口の形と描く間隔(0.1 秒)は [ADR-0063](adr/0063-session-pause-between-slices.md)
  - [x] 12b: 評価中の入力。標準の入力ポートから読むときだけ、入力欄を読み取りの行として使い、読んだ行を履歴の欄にも残す(決定3)。仕組みと、行の単位で渡す規則は [ADR-0064](adr/0064-console-input-from-the-input-pane.md)
  - [x] 12c: 編集の欄の字下げ(閉じていない最も内側の括弧の、同じ行の2つ目の要素(無ければ最初の要素)にそろえ、本体を持つ形の名前は 2 桁下げる。決定4)と、括弧の対応の表示
  - [x] 12d: 編集の欄の逐次検索と、行の番号への移動
  - [x] 12e: 評価の環境の作り直し。編集の欄があるとき、`Ctrl-X Ctrl-R` で環境を作り直してからファイルの全体を評価する(`Session` の公開の形は変えない)
  - [x] 12f: 小さな欠け(低い画面での結果の表示、空の Enter の組、長い式の組の入力、入力欄の読み取りの誤りの `^`、行編集の貼り付けの上限)
  - [ ] 12y: Linux の実際の端末での確認。手順書はエージェントが書き、ユーザーが確かめる。Windows と macOS は入れない(決定5)。2026-12-18 に、確認を v1.6.0 のあとに回し、段階12の完了条件から外した(完了条件に入れるのは手順書まで。決定5の改め)。手順書は suchi/sucheme-zig#403 で、結果はまだ記録されていない
  - [x] 12z: v1.6.0 の準備(担当は評価のレーン)。準備(版、リリースノート、利用者向けの文書、見積りと実績、運用の記録)は、12z の PR で書いた。12y の確認の結果は、v1.6.0 のあとに記録する。先行版は出していない。タグの push とリリースの公開は、ユーザーが行い、2026-12-18 18:49 JST に公開された
- [x] 段階13: 言語の残り。リリース v1.7.0 を想定する。計画書は [plans/0035-phase13-language-leftovers.md](plans/0035-phase13-language-leftovers.md) で、2026-12-18 に合意された(決定 7 点。ユーザーが勧める案を選ぶ委任で答えたもので、委任のもとの決定である)。スライスごとの完了条件と担当は、計画書のスライスの表にある。12y の人による確認は、段階13の完了条件に入れない。v1.7.0 は、2026-12-22 20:02 JST に公開された(先行版は出していない)
  - [x] 13s: 版を `1.7.0-dev` に、`current_stage` を 13 にする(2つの PR。決定6)
  - [x] 13a: `sucheme -` で、プログラムを標準入力から受け取る(v1.6.0 までは 69 で断っていた)。標準入力の全体を読んでから、ファイルの実行と同じ規則で走らせ、`-` の後ろの引数をプログラムへの引数にし、誤りの位置のファイル名を `<stdin>` にし、`--tui -` は 64 で断る(決定2)
  - [x] 13b: マクロが作る最上位の `define` と `define-syntax` を衛生的にする(上の段階6の項目)。別名ごとに、利用者が綴りで書けない内部の名前で束縛する。新しい ADR を書く(決定3)。内部の名前は別名そのもので、最上位の表の副表に束縛した([ADR-0065](adr/0065-hygienic-top-level-definitions-from-macros.md))
  - [x] 13c: 未束縛の変数の参照の誤りに位置を出す。参照を含む最も内側の、位置を記録したリストの位置を節点に持たせる(決定4。上の「段階10以降の見通し」の節の、誤りの位置の項目の残り)。`set!` の未束縛の誤りにも同じ位置を付けた。節点の大きさは変わらない([ADR-0066](adr/0066-unbound-variable-spots.md))
  - [x] 13d: `apply` や `for-each` などを経由したプリミティブの誤りに、利用者が書いた呼び出しの位置を出す。位置を持たない手続きへ入る呼び出しの位置を、継続に印として残す(決定5。ADR-0066 は `main` にあって決定を追記できないので、[ADR-0067](adr/0067-spot-marks-for-procedures-without-places.md) に書いた)
  - [x] 13z: v1.7.0 の準備(担当は言語のレーン)。準備(版、リリースノート、利用者向けの文書、見積りと実績、運用の記録)は、13z の PR で書いた。先行版は出していない(決定7)。タグの push とリリースの公開は、ユーザーが行い、2026-12-22 20:02 JST に公開された
- [x] 段階14: 数の演算の費用と結果。リリース v1.8.0 を想定する。計画書は [plans/0036-phase14-numeric-costs-and-results.md](plans/0036-phase14-numeric-costs-and-results.md) で、2026-12-23 に合意された(決定 9 点)。スライスごとの完了条件と担当は、計画書のスライスの表にある。12y の人による確認は、段階14の完了条件に入れない(決定9)。下の2つの項目は、[design/open-questions.md](design/open-questions.md) の「巨大な bignum の演算の時間」と「複素数の演算の、R7RS が規定しない結果」の行に当たる。v1.8.0 は、2026-12-30 11:50 JST に公開された(先行版は出していない)
  - [x] 14s: 版を `1.8.0-dev` に、`current_stage` を 14 にする(2つの PR。決定7)
  - [x] 14a: 10 進の `number->string` と数の読み取りを分割統治にし、桁数の2乗より遅く伸びるようにする。書き出しの除算の方法は、std の除算の伸びを測ってから、新しい ADR に書く(決定2)。1回の数の手続きを止められないことは、既知の制限として同じ ADR に書く(決定6)
  - [x] 14b: 偏った因数の積を、ブロックに分けた平衡な積にし、ヒープの上限の近くで学校式に切り替わらないようにする。`expt` の伸びを測り、2乗で伸びるなら直す(決定3)
  - [x] 14c: `rationalize` を、整数の組で連分数の項と収束分数を求める形にし、項ごとの約分をやめる(決定4)
  - [x] 14d: 不正確な複素数の除算を、途中の値があふれるか、小さすぎて桁が落ちうるときだけ、2 の累乗でそろえてから割る形にする(今正しい値の末尾の桁を変えないため、Smith の方法は採らない)。正確な0と無限大の積と、不正確な0の複素数での除算は、今の振る舞いを設計文書に決定として書く(決定5)
  - [x] 14z: v1.8.0 の準備(担当は数のレーン)。準備(版、リリースノート、利用者向けの文書、見積りと実績、運用の記録)は、14z の PR で書いた。100 万桁級と 1000 万桁の1回の時間を測り直し、リファレンスの上限の節に書いた(決定6)。先行版は出していない(決定8)。タグの push とリリースの公開は、ユーザーが行い、2026-12-30 11:50 JST に公開された
- [ ] 段階15: 性能。最初に測定の基盤(ベンチマークと比べる手順)を作り、その結果で次を決める。計画書は [plans/0037-phase15-performance.md](plans/0037-phase15-performance.md) で、合意を待っている。スライスごとの作業項目は、合意のときに、ここへ写す
  - [ ] パラメータの読み出しの費用(束縛していないパラメータを読むと、動的点の列を端までたどる。上の段階6の項目)
  - [ ] 値表現をパックドワードに差し替えるか、継続の捕捉をスタックセグメントのコピーにするか、コアIRをバイトコードにするか、`map` と `for-each` を Zig 側へ移すか、GC を起動する閾値([design/open-questions.md](design/open-questions.md) の「段階を定めずに保留しているもの」の、性能の測定を根拠にする行)
- [ ] 段階16(見通し): デバッガ(ステップ実行、機械の状態の表示)。12s の前は段階12の番号で置いていた見通しである
- [ ] 段階17(見通し): 複数の OS 向けの GUI(Tauri など。別の実行ファイルでもよい)。12s の前は段階13の番号で置いていた見通しである

## 利用者向けの文書(段階をまたぐ)

段階に属さず、レーン L9 で進める。計画は [plans/0027-user-documentation.md](plans/0027-user-documentation.md) が正で、2026-10-29 に合意された。

- [x] 文書のコードブロックを走らせて、期待する出力と比べる検査(`tools/check-examples/`、`zig build check-examples`。計画書の D1。決定は [ADR-0048](adr/0048-run-the-examples-of-the-user-documentation.md))。プログラム集の `.scm` を走らせる部分は D7a で足す
- [x] チュートリアル(Lisp 系の言語が初めての読者向け)。計画書の D2 と D4 と D8(1 から 19 章を書き終えた。`eval` と `load` の章は、計画書の章立てにないので、足すかは計画書の「次にやること」で扱う)
- [x] ユーザーズガイド(実行ファイル、REPL、ファイルの実行、ライブラリ、終了コード、Web UI、既知の制限)。計画書の D3。1 から 7 章を書き、コマンドの例を `console` のブロックで走らせる検査を足した。前提のある内容(REPL の行編集、標準入力のプログラム、Web UI の対話と配置)は、前提のスライスのあとに足す
- [x] リファレンスマニュアル(R7RS の節への索引と、sucheme に固有の項目と例。原文で足りるものは節の参照で済ませる)。計画書の D5 と D6(ライブラリの索引と、索引と輸出を突き合わせる検査、固有の項目として、上限、REPL とコマンドライン、誤りの文面、表示の書式、まだ無い機能、R7RS と食い違う箇所を足した。後のスライスが識別子や機能を足したときは、そのスライスが索引の行と項目を直す)
- [ ] プログラム集(実行ファイルで走らせて確かめる `.scm`。分野ごとの目標の本数は計画書の「プログラム集」の表)と、それを走らせる検査。計画書の D7a と D7b と D8 と D9。D9 で、検査が `-I`、引数、標準入力、一時ディレクトリを扱えるようになり、`define-library` の例とファイルを読み書きする例を足した(設計は計画書の「D9 で決めること」)。残り: 計画書の表の分野ごとの目標の本数に足りているかは、確かめていない

完了条件: 文書の中の Scheme のコードと、プログラム集のすべてが、全コミットの CI で走って期待どおりの出力になる。段階8の完了の時点で、計画書の章と項目がそろっている。

## 横断的に続ける作業

- ドキュメントとコードの整合性チェックを節目ごとに実施する。
- PR は自前の敵対的レビューを実行し、必須の新規指摘ゼロになるまで修正する([ADR-0027](adr/0027-severity-by-consequence-and-a-cost-side-stop.md))。推奨と任意は `docs/review/` に記録して該当する段階の作業項目に回す。手順の正は `AGENTS.md` の「PR・レビュー・マージ」の節である。「この詳細が未規定である」という指摘のうち実装時に決めると判断したものは [design/open-questions.md](design/open-questions.md) に記録して閉じる([ADR-0018](adr/0018-incremental-vertical-slices.md))。
- 技術選択と設計判断、およびレビュー提案をあえて採用しない場合は ADR に記録する。
- 段階の完了時に、確定したことを設計ドキュメントまたはコードのコメントに書き、[design/open-questions.md](design/open-questions.md) から該当する行を消す。
- 1コミット=1論理変更を守る。コミットは節目ごとに作り、push はまとめる(`AGENTS.md` の進め方の「Actions の分数」の規則)。

- [x] ヒープの上限に届くまでの時間(小さなセルを重ねる入力で 40 秒を超える)の調査と対策。計画書 [0029](plans/0029-heap-limit-slow-exhaustion.md) のスライス H1(再測定と仮説)、H2(内訳の計測)、H3(案 B、回収 1 回の費用の削減。セルをチャンクから切り出し、掃除をメモリの順の走査にした)は終えた。`grow` が上限に届くまでの時間は、ReleaseSafe で約 43 秒から約 22 秒、Debug で約 60 秒から約 37 秒になった。案 A(待ち時間の上限を、挙動の変更で設ける)は、B1 で待ち時間が縮み、挙動の変更を伴うため、見送りと決まった。Issue は [suchi/sucheme-zig#291](https://github.com/suchi/sucheme-zig/issues/291)

## 未確定の事項

[design/open-questions.md](design/open-questions.md) が正である。決める段階と、何を根拠に決めるかをそこに記録する。このファイルには複製しない。
