#!/usr/bin/env python3
"""
Reproducible exporter for Hayn's on-device music removal models (TIGER-DnR).

Exports the single music-separation branch (1,407,282 parameters) of
JusperLee/TIGER-DnR (Apache-2.0) as three static-shape spectral graphs for
T=256 STFT frames (n_fft=2048, hop_length=512, 44.1 kHz mono, 2.9605 s window):

  1. tiger_enc_T256:      [1, 2, 1025, 256] -> [1, 132, 57, 256]
  2. tiger_sep_step_T256: (x, mixture, is_first) -> x_out  (run 8x per chunk)
  3. tiger_dec_T256:      [1, 132, 57, 256] -> [1, 2, 1025, 256] (music complex mask)

Usage:
  python tool/music_removal/export_models.py --target coreml --out ios/Runner/Models/tiger_dnr
  python tool/music_removal/export_models.py --target litert --out android/app/src/main/assets/models/tiger_dnr
"""
from __future__ import annotations

import argparse
import os
import subprocess
import tempfile
import numpy as np
import torch
import torch.nn as nn


def adaptive_avg_pool1d_matrix(in_len: int, out_len: int) -> torch.Tensor:
    mat = torch.zeros(out_len, in_len, dtype=torch.float32)
    for o in range(out_len):
        start = (o * in_len) // out_len
        end = ((o + 1) * in_len + out_len - 1) // out_len
        mat[o, start:end] = 1.0 / (end - start)
    return mat


def nearest_resample_matrix(in_len: int, out_len: int) -> torch.Tensor:
    mat = torch.zeros(out_len, in_len, dtype=torch.float32)
    scale = in_len / out_len
    for o in range(out_len):
        src = min(in_len - 1, int(o * scale))
        mat[o, src] = 1.0
    return mat


class StaticInjectionMultiSum(nn.Module):
    def __init__(self, orig: nn.Module, in_len: int, out_len: int):
        super().__init__()
        self.local_embedding = orig.local_embedding
        self.global_embedding = orig.global_embedding
        self.global_act = orig.global_act
        self.act = orig.act
        buf = nearest_resample_matrix(in_len, out_len) if in_len != out_len else None
        self.register_buffer("resample_mat", buf)

    def forward(self, x_l: torch.Tensor, x_g: torch.Tensor) -> torch.Tensor:
        local_feat = self.local_embedding(x_l)
        sig_act = self.act(self.global_act(x_g))
        global_feat = self.global_embedding(x_g)
        if self.resample_mat is not None:
            sig_act = torch.matmul(sig_act, self.resample_mat.t())
            global_feat = torch.matmul(global_feat, self.resample_mat.t())
        return local_feat * sig_act + global_feat


class StaticUConvBlock(nn.Module):
    def __init__(self, orig: nn.Module, seq_len: int):
        super().__init__()
        self.proj_1x1 = orig.proj_1x1
        self.depth = orig.depth
        self.spp_dw = orig.spp_dw
        self.res_conv = orig.res_conv
        self.globalatt = orig.globalatt

        lens = [seq_len]
        for _ in range(1, self.depth):
            lens.append((lens[-1] + 1) // 2)
        target_len = lens[-1]
        for idx, length in enumerate(lens):
            buf = adaptive_avg_pool1d_matrix(length, target_len) if length != target_len else None
            self.register_buffer(f"pool_mat_{idx}", buf)

        self.loc_glo_fus = nn.ModuleList([
            StaticInjectionMultiSum(orig.loc_glo_fus[i], target_len, lens[i])
            for i in range(self.depth)
        ])
        self.last_layer = nn.ModuleList([
            StaticInjectionMultiSum(
                orig.last_layer[i],
                lens[i - 1] if i == self.depth - 2 else lens[i + 1],
                lens[i],
            )
            for i in range(self.depth - 1)
        ])

    def forward(self, x: torch.Tensor) -> torch.Tensor:
        residual = x
        out = [self.spp_dw[0](self.proj_1x1(x))]
        for k in range(1, self.depth):
            out.append(self.spp_dw[k](out[-1]))
        global_f = out[-1]
        for idx in range(self.depth - 1):
            mat = getattr(self, f"pool_mat_{idx}")
            global_f = global_f + torch.matmul(out[idx], mat.t())
        global_f = self.globalatt(global_f)
        fused = [self.loc_glo_fus[i](out[i], global_f) for i in range(self.depth)]
        expanded = None
        for i in range(self.depth - 2, -1, -1):
            expanded = self.last_layer[i](fused[i], fused[i - 1] if i == self.depth - 2 else expanded)
        return self.res_conv(expanded) + residual


class TigerEncoder(nn.Module):
    def __init__(self, tiger_music: nn.Module):
        super().__init__()
        self.band_width = list(tiger_music.band_width)
        self.BN = tiger_music.BN

    def forward(self, spec_ri: torch.Tensor) -> torch.Tensor:
        frames = spec_ri.shape[3]
        feats = []
        idx = 0
        for i, bw in enumerate(self.band_width):
            feats.append(self.BN[i](spec_ri[:, :, idx:idx + bw, :].reshape(1, bw * 2, frames)))
            idx += bw
        return torch.stack(feats, dim=2)


class SingleStepSeparator(nn.Module):
    def __init__(self, orig_sep: nn.Module, nband: int, nframes: int):
        super().__init__()
        self.freq_uconv = StaticUConvBlock(orig_sep.freq_path[0], nband)
        self.freq_mhsa = orig_sep.freq_path[1]
        self.freq_ln = orig_sep.freq_path[2]
        self.frame_uconv = StaticUConvBlock(orig_sep.frame_path[0], nframes)
        self.frame_mhsa = orig_sep.frame_path[1]
        self.frame_ln = orig_sep.frame_path[2]
        self.concat_block = orig_sep.concat_block
        self.nband = nband
        self.nframes = nframes

    def forward(self, x: torch.Tensor, mixture: torch.Tensor, is_first: torch.Tensor) -> torch.Tensor:
        channels = x.shape[1]
        mixed = self.concat_block(mixture + x)
        inp = is_first * x + (1.0 - is_first) * mixed
        residual = inp
        xf = inp.permute(0, 3, 1, 2).contiguous().reshape(self.nframes, channels, self.nband)
        freq = self.freq_uconv(xf).reshape(1, self.nframes, channels, self.nband).permute(0, 2, 1, 3).contiguous()
        x = self.freq_ln(self.freq_mhsa(freq)).permute(0, 1, 3, 2).contiguous() + residual
        residual = x
        xt = x.permute(0, 2, 1, 3).contiguous().reshape(self.nband, channels, self.nframes)
        frame = self.frame_uconv(xt).reshape(1, self.nband, channels, self.nframes).permute(0, 2, 1, 3).contiguous()
        return self.frame_ln(self.frame_mhsa(frame)) + residual


class TigerDecoder(nn.Module):
    def __init__(self, tiger_music: nn.Module):
        super().__init__()
        self.band_width = list(tiger_music.band_width)
        self.num_output = tiger_music.num_output
        self.mask = tiger_music.mask

    def forward(self, sep: torch.Tensor) -> torch.Tensor:
        frames = sep.shape[3]
        mrs, mis = [], []
        for i, bw in enumerate(self.band_width):
            out = self.mask[i](sep[:, :, i, :]).reshape(2, 2 * self.num_output, bw, frames)
            m = (out[0] * torch.sigmoid(out[1])).reshape(2, self.num_output, bw, frames)
            mr, mi = m[0], m[1]
            mr = mr - (mr.sum(dim=0, keepdim=True) - 1.0) / self.num_output
            mi = mi - mi.sum(dim=0, keepdim=True) / self.num_output
            mrs.append(mr[0:1].unsqueeze(0))
            mis.append(mi[0:1].unsqueeze(0))
        return torch.cat([torch.cat(mrs, dim=2), torch.cat(mis, dim=2)], dim=1)


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--target", choices=["coreml", "litert"], required=True)
    parser.add_argument("--out", required=True)
    parser.add_argument("--frames", type=int, default=256)
    args = parser.parse_args()

    from look2hear.models.tiger_dnr import TIGERDNR

    tiger = TIGERDNR.from_pretrained("JusperLee/TIGER-DnR").eval()
    frames = args.frames
    enc = TigerEncoder(tiger.music).eval()
    sep = SingleStepSeparator(tiger.music.separator, tiger.music.nband, frames).eval()
    dec = TigerDecoder(tiger.music).eval()

    spec_ri = torch.randn(1, 2, 1025, frames)
    with torch.no_grad():
        x0 = enc(spec_ri)

    os.makedirs(args.out, exist_ok=True)
    specs = [
        (f"tiger_enc_T{frames}", enc, (spec_ri,), ["spec_ri"], ["x0"]),
        # Distinct tensors (not aliased) so torch.export preserves both inputs.
        (f"tiger_sep_step_T{frames}", sep, (x0.clone(), torch.randn_like(x0), torch.tensor([0.0])),
         ["x", "mixture", "is_first"], ["x_out"]),
        (f"tiger_dec_T{frames}", dec, (x0.clone(),), ["sep"], ["music_mask_ri"]),
    ]

    if args.target == "coreml":
        import coremltools as ct
        with tempfile.TemporaryDirectory() as tmp:
            for name, mod, inputs, in_names, out_names in specs:
                ep = torch.export.export(mod, inputs).run_decompositions({})
                mlmodel = ct.convert(
                    ep,
                    inputs=[ct.TensorType(name=n, shape=t.shape, dtype=np.float32) for n, t in zip(in_names, inputs)],
                    outputs=[ct.TensorType(name=n, dtype=np.float32) for n in out_names],
                    compute_precision=ct.precision.FLOAT16,
                    minimum_deployment_target=ct.target.iOS17,
                    compute_units=ct.ComputeUnit.ALL,
                )
                pkg = os.path.join(tmp, f"{name}.mlpackage")
                mlmodel.save(pkg)
                subprocess.run(["xcrun", "coremlcompiler", "compile", pkg, args.out], check=True)
                print(f"Compiled {name}.mlmodelc -> {args.out}")
    else:
        import litert_torch
        for name, mod, inputs, _, _ in specs:
            edge = litert_torch.convert(mod, inputs)
            out_path = os.path.join(args.out, f"{name}.tflite")
            edge.export(out_path)
            print(f"Exported {out_path} ({os.path.getsize(out_path) / 1024 / 1024:.2f} MB)")


if __name__ == "__main__":
    main()
