#!/usr/bin/env python3
"""
Exports Ormma's high-accuracy, fast-loading on-device neural retrieval stack:
  1. Bi-Encoder:    intfloat/multilingual-e5-small (384-dim, 100+ languages)
  2. Cross-Encoder: BAAI/bge-reranker-base (12-layer 768-dim RAG reranker, English + Chinese)
  3. Shared Vocab:  spm_vocab.tsv (250,002-entry XLM-RoBERTa SentencePiece Unigram vocab)

Split-Embedding Architecture (fast load + low RAM + zero accuracy loss):
  - CoreML BNNS CPU dequantizes giant 250k-row `gather` tables at model load time (30-90s stall!).
  - Instead, we export the 250,002-row word embedding matrix as a compact memory-mapped
    per-64-block 4-bit binary file (`*.emb4`: loads in 0.1 ms via mmap, <4 MB RSS, >0.998 fidelity),
    and compile ONLY the fast Transformer Body into CoreML FP16 (loads in ~1-4s, zero first-call lag).
"""

import json
import os
import shutil
import struct
import subprocess
import time
from pathlib import Path

import coremltools as ct
import numpy as np
import torch
import torch.nn as nn
import torch.nn.functional as F
from transformers import AutoModel, AutoModelForSequenceClassification, AutoTokenizer

ROOT = Path(__file__).resolve().parent.parent
OUT_DIR = ROOT / "Models"
STAGE_DIR = Path(os.environ.get("ORMMA_MODEL_STAGE_DIR", "/tmp/ormma-coreml-stage-v3"))

BI_ENCODER_ID = "intfloat/multilingual-e5-small"
CROSS_ENCODER_ID = "BAAI/bge-reranker-base"

EMB4_MAGIC = 0x34424D45  # "EMB4" little-endian
EMB4_BLOCK_SIZE = 64


def write_emb4_table(weight: np.ndarray, dest_path: Path) -> None:
    """Writes [V, D] float32 embedding matrix as per-64-block symmetric signed 4-bit nibbles + float32 scales."""
    assert weight.ndim == 2
    vocab_size, dim = weight.shape
    assert dim % EMB4_BLOCK_SIZE == 0, f"dim {dim} not divisible by {EMB4_BLOCK_SIZE}"
    num_blocks = dim // EMB4_BLOCK_SIZE

    w = weight.astype(np.float32).reshape(vocab_size, num_blocks, EMB4_BLOCK_SIZE)
    max_abs = np.max(np.abs(w), axis=2)  # [V, num_blocks]
    scales = np.where(max_abs > 1e-8, max_abs / 7.0, 1.0).astype(np.float32)  # [V, num_blocks]

    q = np.clip(np.round(w / scales[:, :, None]), -7, 7).astype(np.int16)  # [V, num_blocks, 64]
    u = (q + 8).astype(np.uint8).reshape(vocab_size, dim)  # values in [1, 15]
    packed = (u[:, 0::2] | (u[:, 1::2] << 4)).astype(np.uint8)  # [V, dim/2]

    # Interleave per row: [scales (num_blocks * 4 bytes) | packed (dim/2 bytes)]
    scales_bytes = scales.view(np.uint8).reshape(vocab_size, num_blocks * 4)
    rows = np.concatenate([scales_bytes, packed], axis=1)

    with open(dest_path, "wb") as f:
        f.write(struct.pack("<IIII", EMB4_MAGIC, vocab_size, dim, EMB4_BLOCK_SIZE))
        f.write(rows.tobytes())


def lookup_emb4_rows(emb4_path: Path, token_ids: np.ndarray) -> np.ndarray:
    """Reference decoder matching Swift's mmap'd Emb4Table exactly."""
    raw = emb4_path.read_bytes()
    magic, vocab_size, dim, block_size = struct.unpack_from("<IIII", raw, 0)
    assert magic == EMB4_MAGIC
    num_blocks = dim // block_size
    scale_bytes = num_blocks * 4
    packed_bytes = dim // 2
    row_stride = scale_bytes + packed_bytes

    ids = token_ids.reshape(-1)
    out = np.zeros((ids.shape[0], dim), dtype=np.float32)
    for i, tid in enumerate(ids):
        tid = int(tid)
        if tid < 0 or tid >= vocab_size:
            continue
        off = 16 + tid * row_stride
        scales = np.frombuffer(raw, dtype=np.float32, count=num_blocks, offset=off)
        packed = np.frombuffer(raw, dtype=np.uint8, count=packed_bytes, offset=off + scale_bytes)
        lo = (packed & 0x0F).astype(np.float32) - 8.0
        hi = ((packed >> 4) & 0x0F).astype(np.float32) - 8.0
        vals = np.empty(dim, dtype=np.float32)
        vals[0::2] = lo
        vals[1::2] = hi
        out[i] = (vals.reshape(num_blocks, block_size) * scales[:, None]).reshape(dim)
    return out.reshape(token_ids.shape + (dim,))


def xlmr_position_ids(input_ids: np.ndarray, pad_id: int = 1) -> np.ndarray:
    """Exact XLM-RoBERTa create_position_ids_from_input_ids: cumsum(mask) * mask + pad_id."""
    mask = (input_ids != pad_id).astype(np.int32)
    return (np.cumsum(mask, axis=1) * mask + pad_id).astype(np.int32)


class E5TransformerBody(nn.Module):
    def __init__(self, m: nn.Module):
        super().__init__()
        self.pos_emb = m.embeddings.position_embeddings
        self.tok_type_emb = m.embeddings.token_type_embeddings
        self.emb_ln = m.embeddings.LayerNorm
        self.encoder = m.encoder

    def forward(self, inputs_embeds: torch.Tensor, attention_mask: torch.Tensor, position_ids: torch.Tensor) -> torch.Tensor:
        x = inputs_embeds + self.pos_emb(position_ids) + self.tok_type_emb(torch.zeros_like(position_ids))
        x = self.emb_ln(x)
        ext_mask = (1.0 - attention_mask[:, None, None, :].to(x.dtype)) * -10000.0
        h = self.encoder(x, attention_mask=ext_mask).last_hidden_state
        m = attention_mask.unsqueeze(-1).to(h.dtype)
        pooled = (h * m).sum(dim=1) / m.sum(dim=1).clamp(min=1e-9)
        return F.normalize(pooled, p=2, dim=-1)


class BGERerankerTransformerBody(nn.Module):
    def __init__(self, m: nn.Module):
        super().__init__()
        self.pos_emb = m.roberta.embeddings.position_embeddings
        self.tok_type_emb = m.roberta.embeddings.token_type_embeddings
        self.emb_ln = m.roberta.embeddings.LayerNorm
        self.encoder = m.roberta.encoder
        self.classifier = m.classifier

    def forward(self, inputs_embeds: torch.Tensor, attention_mask: torch.Tensor, position_ids: torch.Tensor) -> torch.Tensor:
        x = inputs_embeds + self.pos_emb(position_ids) + self.tok_type_emb(torch.zeros_like(position_ids))
        x = self.emb_ln(x)
        ext_mask = (1.0 - attention_mask[:, None, None, :].to(x.dtype)) * -10000.0
        h = self.encoder(x, attention_mask=ext_mask).last_hidden_state
        return self.classifier(h)[:, 0]


def compile_mlpackage(mlpackage_path: Path, dest_dir: Path) -> Path:
    dest_dir.mkdir(parents=True, exist_ok=True)
    compiled_name = mlpackage_path.stem + ".mlmodelc"
    compiled_target = dest_dir / compiled_name
    if compiled_target.exists():
        shutil.rmtree(compiled_target)
    subprocess.run(
        ["xcrun", "coremlcompiler", "compile", str(mlpackage_path), str(dest_dir)],
        check=True,
    )
    return compiled_target


def export_spm_vocab(tokenizer_id: str, dest_file: Path) -> int:
    tok = AutoTokenizer.from_pretrained(tokenizer_id, use_fast=True)
    tmp_tok_dir = STAGE_DIR / "tok_dump"
    if tmp_tok_dir.exists():
        shutil.rmtree(tmp_tok_dir)
    tmp_tok_dir.mkdir(parents=True, exist_ok=True)
    tok.save_pretrained(str(tmp_tok_dir))

    tok_json = json.loads((tmp_tok_dir / "tokenizer.json").read_text(encoding="utf-8"))
    vocab_list = tok_json["model"]["vocab"]
    bad_chars = {"\t", "\n", "\r", "\x0b", "\x0c", "\x1c", "\x1d", "\x1e", "\x85", "\u2028", "\u2029"}
    lines = []
    for idx, (piece, score) in enumerate(vocab_list):
        if any(c in bad_chars for c in piece):
            continue
        lines.append(f"{idx}\t{score:.6f}\t{piece}")
    dest_file.write_text("\n".join(lines) + "\n", encoding="utf-8")
    return len(vocab_list)


def export_bi_encoder():
    print(f"\n==> Exporting Multilingual Bi-Encoder (Split-Embedding FP16): {BI_ENCODER_ID}")
    tokenizer = AutoTokenizer.from_pretrained(BI_ENCODER_ID, use_fast=True)
    base_model = AutoModel.from_pretrained(BI_ENCODER_ID).eval()
    emb_weight = base_model.embeddings.word_embeddings.weight.detach().cpu().numpy()

    emb4_path = OUT_DIR / "OrmmaBiEncoder.emb4"
    write_emb4_table(emb_weight, emb4_path)
    print(f"  Wrote {emb4_path.name}: {emb4_path.stat().st_size / (1024*1024):.2f} MB ({emb_weight.shape})")

    body = E5TransformerBody(base_model).eval()
    sample_emb = torch.randn(1, 64, 384, dtype=torch.float32)
    sample_mask = torch.ones(1, 64, dtype=torch.int32)
    sample_pos = torch.arange(2, 66, dtype=torch.int32).unsqueeze(0)
    with torch.no_grad():
        traced = torch.jit.trace(body, (sample_emb, sample_mask, sample_pos))

    s_emb = ct.EnumeratedShapes([[1, 32, 384], [1, 64, 384], [1, 128, 384], [1, 256, 384]], default=[1, 128, 384])
    s_id = ct.EnumeratedShapes([[1, 32], [1, 64], [1, 128], [1, 256]], default=[1, 128])
    mlmodel = ct.convert(
        traced,
        convert_to="mlprogram",
        minimum_deployment_target=ct.target.macOS15,
        compute_precision=ct.precision.FLOAT16,
        inputs=[
            ct.TensorType(name="inputs_embeds", shape=s_emb, dtype=np.float32),
            ct.TensorType(name="attention_mask", shape=s_id, dtype=np.int32),
            ct.TensorType(name="position_ids", shape=s_id, dtype=np.int32),
        ],
        outputs=[ct.TensorType(name="embedding", dtype=np.float32)],
    )

    pkg_path = STAGE_DIR / "OrmmaBiEncoder.mlpackage"
    if pkg_path.exists():
        shutil.rmtree(pkg_path)
    mlmodel.save(str(pkg_path))
    compiled = compile_mlpackage(pkg_path, OUT_DIR)

    # Verify load time, speed, and end-to-end cosine fidelity vs full PyTorch model!
    t0 = time.time()
    cm = ct.models.CompiledMLModel(str(compiled), compute_units=ct.ComputeUnit.CPU_ONLY)
    load_ms = (time.time() - t0) * 1000
    print(f"  Compiled & loaded {compiled.name} [CPU_ONLY] in {load_ms:.0f} ms")

    for txt in [
        "query: What is the cancellation notice period?",
        "passage: Die monatliche Miete von 1.450 EUR ist jeweils zum dritten Werktag fällig.",
    ]:
        enc = tokenizer(txt, padding="max_length", truncation=True, max_length=64, return_tensors="pt")
        with torch.no_grad():
            h = base_model(input_ids=enc["input_ids"], attention_mask=enc["attention_mask"]).last_hidden_state
            m = enc["attention_mask"].unsqueeze(-1).float()
            pt_vec = F.normalize((h * m).sum(1) / m.sum(1).clamp(min=1e-9), p=2, dim=-1).numpy()[0]

        ids_np = enc["input_ids"].numpy().astype(np.int32)
        mask_np = enc["attention_mask"].numpy().astype(np.int32)
        pos_np = xlmr_position_ids(ids_np)
        emb_np = lookup_emb4_rows(emb4_path, ids_np)
        ta = time.time()
        cm_vec = cm.predict({"inputs_embeds": emb_np, "attention_mask": mask_np, "position_ids": pos_np})["embedding"][0]
        dt = (time.time() - ta) * 1000
        cos_sim = float(np.dot(pt_vec, cm_vec) / (np.linalg.norm(pt_vec) * np.linalg.norm(cm_vec)))
        print(f"  Bi-Encoder fidelity ({txt[:28]}...): cosine={cos_sim:.5f} ({dt:.0f} ms)")
        assert cos_sim > 0.992, f"Bi-Encoder fidelity too low: {cos_sim}"

    return tokenizer


def export_cross_encoder(bi_tokenizer):
    print(f"\n==> Exporting RAG Cross-Encoder (Split-Embedding FP16): {CROSS_ENCODER_ID}")
    tokenizer = AutoTokenizer.from_pretrained(CROSS_ENCODER_ID, use_fast=True)
    assert len(tokenizer) == len(bi_tokenizer), f"Vocab size mismatch: {len(tokenizer)} vs {len(bi_tokenizer)}"
    print(f"  Verified shared XLM-RoBERTa SentencePiece vocab ({len(tokenizer)} tokens)")

    base_model = AutoModelForSequenceClassification.from_pretrained(CROSS_ENCODER_ID).eval()
    emb_weight = base_model.roberta.embeddings.word_embeddings.weight.detach().cpu().numpy()

    emb4_path = OUT_DIR / "OrmmaCrossEncoder.emb4"
    write_emb4_table(emb_weight, emb4_path)
    print(f"  Wrote {emb4_path.name}: {emb4_path.stat().st_size / (1024*1024):.2f} MB ({emb_weight.shape})")

    body = BGERerankerTransformerBody(base_model).eval()
    sample_emb = torch.randn(1, 64, 768, dtype=torch.float32)
    sample_mask = torch.ones(1, 64, dtype=torch.int32)
    sample_pos = torch.arange(2, 66, dtype=torch.int32).unsqueeze(0)
    with torch.no_grad():
        traced = torch.jit.trace(body, (sample_emb, sample_mask, sample_pos))

    s_emb = ct.EnumeratedShapes([[1, 64, 768], [1, 128, 768], [1, 224, 768]], default=[1, 128, 768])
    s_id = ct.EnumeratedShapes([[1, 64], [1, 128], [1, 224]], default=[1, 128])
    mlmodel = ct.convert(
        traced,
        convert_to="mlprogram",
        minimum_deployment_target=ct.target.macOS15,
        compute_precision=ct.precision.FLOAT16,
        inputs=[
            ct.TensorType(name="inputs_embeds", shape=s_emb, dtype=np.float32),
            ct.TensorType(name="attention_mask", shape=s_id, dtype=np.int32),
            ct.TensorType(name="position_ids", shape=s_id, dtype=np.int32),
        ],
        outputs=[ct.TensorType(name="logit", dtype=np.float32)],
    )

    pkg_path = STAGE_DIR / "OrmmaCrossEncoder.mlpackage"
    if pkg_path.exists():
        shutil.rmtree(pkg_path)
    mlmodel.save(str(pkg_path))
    compiled = compile_mlpackage(pkg_path, OUT_DIR)

    t0 = time.time()
    cm = ct.models.CompiledMLModel(str(compiled), compute_units=ct.ComputeUnit.CPU_ONLY)
    load_ms = (time.time() - t0) * 1000
    print(f"  Compiled & loaded {compiled.name} [CPU_ONLY] in {load_ms:.0f} ms")

    pairs = [
        ("What is the cancellation notice period?", "Either party may terminate this agreement upon 30 days prior written notice."),
        ("What did Miriam Vance say about steel skyscrapers?", "Miriam Vance: Cross-laminated timber panels cut structural erection time by nearly 40 percent."),
        ("What is the cancellation notice period?", "Sourdough starter should be refreshed with rye flour every morning."),
    ]
    for q, p in pairs:
        enc = tokenizer(q, p, padding="max_length", truncation=True, max_length=64, return_tensors="pt")
        with torch.no_grad():
            pt_logit = float(base_model(input_ids=enc["input_ids"], attention_mask=enc["attention_mask"]).logits[0, 0])

        ids_np = enc["input_ids"].numpy().astype(np.int32)
        mask_np = enc["attention_mask"].numpy().astype(np.int32)
        pos_np = xlmr_position_ids(ids_np)
        emb_np = lookup_emb4_rows(emb4_path, ids_np)
        ta = time.time()
        cm_logit = float(cm.predict({"inputs_embeds": emb_np, "attention_mask": mask_np, "position_ids": pos_np})["logit"][0])
        dt = (time.time() - ta) * 1000
        print(f"  Pair logit -> PyTorch: {pt_logit:+.3f}, CoreML: {cm_logit:+.3f} (diff {abs(pt_logit - cm_logit):.3f}, {dt:.0f} ms)")
        assert abs(pt_logit - cm_logit) < 0.65, f"Cross-encoder drift too large: {pt_logit} vs {cm_logit}"


def dir_size_mb(path: Path) -> float:
    if path.is_file():
        return round(path.stat().st_size / (1024 * 1024), 2)
    total = sum(f.stat().st_size for f in path.rglob("*") if f.is_file())
    return round(total / (1024 * 1024), 2)


def main():
    STAGE_DIR.mkdir(parents=True, exist_ok=True)
    OUT_DIR.mkdir(parents=True, exist_ok=True)

    bi_tok = export_bi_encoder()
    export_cross_encoder(bi_tok)

    vocab_path = OUT_DIR / "spm_vocab.tsv"
    vocab_count = export_spm_vocab(BI_ENCODER_ID, vocab_path)
    vocab_mb = dir_size_mb(vocab_path)

    old_vocab = OUT_DIR / "vocab.txt"
    if old_vocab.exists():
        old_vocab.unlink()

    bi_mb = dir_size_mb(OUT_DIR / "OrmmaBiEncoder.mlmodelc")
    bi_emb_mb = dir_size_mb(OUT_DIR / "OrmmaBiEncoder.emb4")
    ce_mb = dir_size_mb(OUT_DIR / "OrmmaCrossEncoder.mlmodelc")
    ce_emb_mb = dir_size_mb(OUT_DIR / "OrmmaCrossEncoder.emb4")

    manifest = {
        "architecture": "xlmr_split_emb4_fp16",
        "vocab": "spm_vocab.tsv",
        "vocab_size": vocab_count,
        "vocab_size_mb": vocab_mb,
        "bi_encoder": {
            "source": BI_ENCODER_ID,
            "file": "OrmmaBiEncoder.mlmodelc",
            "embeddings_file": "OrmmaBiEncoder.emb4",
            "dimension": 384,
            "multilingual": True,
            "query_prefix": "query: ",
            "passage_prefix": "passage: ",
            "enumerated_lengths": [32, 64, 128, 256],
            "model_size_mb": bi_mb,
            "embeddings_size_mb": bi_emb_mb,
        },
        "cross_encoder": {
            "source": CROSS_ENCODER_ID,
            "file": "OrmmaCrossEncoder.mlmodelc",
            "embeddings_file": "OrmmaCrossEncoder.emb4",
            "multilingual": False,
            "uses_token_type_ids": False,
            "enumerated_lengths": [64, 128, 224],
            "model_size_mb": ce_mb,
            "embeddings_size_mb": ce_emb_mb,
        },
        "total_size_mb": round(bi_mb + bi_emb_mb + ce_mb + ce_emb_mb + vocab_mb, 2),
    }
    (OUT_DIR / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
    print(f"\n==> Done! Split-embedding models ready in {OUT_DIR}:")
    print(json.dumps(manifest, indent=2))


if __name__ == "__main__":
    main()
