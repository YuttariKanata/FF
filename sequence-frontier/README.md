# Sequence Frontier

FactorDB の未分解候補を収集し、通常の ECM / GNFS で分解し、検証済みの因数と発見記録を FactorDB に登録するツール群です。

**Python 版を利用する場合は [python/README.md](python/README.md) を参照してください。** Python 版は標準ライブラリのみで動作し、FactorDB 通信と sequence walk を Python で行い、数体篩の計算には既存の YAFU 実行ファイルを利用します。uv では `uv run --no-project python .\\sequence-frontier\\python\\ff_sequence.py --help` で起動できます。

このフォルダは既存の Bell 数パイプラインとは独立しています。既存の PowerShell スクリプトも引き続き利用できます。
