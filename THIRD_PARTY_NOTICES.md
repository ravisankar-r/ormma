# Third-Party Notices

Ormma's own code is MIT licensed (see `LICENSE`). The model weights are **not** stored in this repository. `scripts/export-models.sh` (which runs `scripts/export-coreml-models.py`) downloads them from Hugging Face and converts them for local use. `scripts/fetch-models.sh` downloads the converted result from a GitHub release. Each model keeps its own licence. The licences below come from the model cards as last known; this file was written without network access, so anything marked **verify** must be checked against the live model card before you redistribute a built app.

| Model (Hugging Face) | Role | Licence | Conversion done by the script |
| --- | --- | --- | --- |
| [`intfloat/multilingual-e5-small`](https://huggingface.co/intfloat/multilingual-e5-small) | Bi-encoder for dense retrieval (384 dimensions) | MIT | Converted to Core ML (`OrmmaBiEncoder.mlmodelc`) with enumerated sequence lengths. The transformer body is int8-quantised. The token embedding table is split out and stored in the compact `.emb4` format (`OrmmaBiEncoder.emb4`, block-quantised 4-bit). |
| [`deepset/xlm-roberta-base-squad2`](https://huggingface.co/deepset/xlm-roberta-base-squad2) | Default extractive question-answering reader | CC BY 4.0. Fine-tuned by deepset from XLM-RoBERTa base (MIT, Meta AI) on SQuAD 2.0 (CC BY-SA 4.0, Rajpurkar et al.). **Verify** the exact licence text on the model card. | Converted to Core ML (`OrmmaQAReader.mlmodelc`), int8 body, with the embedding table in `.emb4` (`OrmmaQAReader.emb4`). No weights were retrained. |
| [`deepset/minilm-uncased-squad2`](https://huggingface.co/deepset/minilm-uncased-squad2) | Optional smaller reader, only if you run the script with `--qa-model minilm` or `both` | **Verify.** Listed as CC BY 4.0 on the model card as last known. Fine-tuned from `microsoft/MiniLM-L12-H384-uncased` (MIT, **verify**) on SQuAD 2.0 (CC BY-SA 4.0). | Converted to Core ML with an int8 body. Its WordPiece vocabulary is copied to `qa_vocab.txt`. |
| XLM-R SentencePiece vocabulary (from the tokenizer of `intfloat/multilingual-e5-small`, which is the `sentencepiece.bpe.model` of XLM-RoBERTa) | Tokenizer for the bi-encoder and the XLM-R reader | MIT (XLM-RoBERTa, Meta AI). **Verify** against the tokenizer files of the model repository. | Re-written as a compact, memory-mappable binary file (`spm_vocab.bin`). Pieces and scores are unchanged. |

## Attribution

- E5: Wang et al., "Multilingual E5 Text Embeddings: A Technical Report" (2024).
- XLM-RoBERTa: Conneau et al., "Unsupervised Cross-lingual Representation Learning at Scale" (2020).
- SQuAD 2.0: Rajpurkar, Jia and Liang, "Know What You Don't Know: Unanswerable Questions for SQuAD" (2018). Licensed CC BY-SA 4.0.
- Fine-tuned readers: deepset GmbH, via Hugging Face.

If you distribute a build that includes the converted models, keep this file with it. CC BY 4.0 requires credit and a statement that changes were made (the conversion described above).
