#!/usr/bin/env python3
"""Translate only SHA-pinned ArtCNN graphs into Core ML ML Programs. Never bypass parity to package."""
import argparse
import json
from pathlib import Path
import sys
import tempfile

import coremltools as ct
from coremltools.converters.mil import Builder as mb
from coremltools.converters.mil.mil import types
import numpy as np
import onnx
from onnx import helper, numpy_helper
import onnxruntime as ort
from orbit_neural_prepare_r10 import MODELS, LICENSE_SHA256, TAG, verify

SHAPE = (1, 1, 128, 128)
OUT_SHAPE = (1, 1, 256, 256)
OPS = ['Conv', 'Conv', 'Relu', 'Conv', 'Relu', 'Conv', 'Relu', 'Conv', 'Relu',
       'Conv', 'Add', 'Conv', 'DepthToSpace', 'Clip']


def program(raw):
    source = onnx.load_model_from_string(raw)
    onnx.checker.check_model(source)
    g = source.graph
    weights = {}
    for initializer in g.initializer:
        if initializer.data_location == onnx.TensorProto.EXTERNAL or initializer.external_data:
            raise ValueError('External tensor data is forbidden')
        data = numpy_helper.to_array(initializer)
        if data.dtype != np.float32 or not np.isfinite(data).all():
            raise ValueError(f'Unexpected initializer: {initializer.name}')
        weights[initializer.name] = data
    if ([v.name for v in g.input] != ['input'] or [v.name for v in g.output] != ['output']
            or [n.op_type for n in g.node] != OPS):
        raise ValueError('Unknown ArtCNN graph; refusing approximate conversion')

    @mb.program(input_specs=[mb.TensorSpec(shape=SHAPE, dtype=types.fp32)], opset_version=ct.target.iOS18)
    def mil(luma):
        values = {'input': luma, **weights}
        for n in g.node:
            if n.domain not in ('', 'ai.onnx') or len(n.output) != 1:
                raise ValueError(f'Unsupported node: {n.name}')
            a = {v.name: helper.get_attribute_value(v) for v in n.attribute}
            xs = [values[k] for k in n.input]
            if n.op_type == 'Conv' and a == {'strides': [1, 1], 'dilations': [1, 1], 'auto_pad': b'SAME_UPPER'} and len(xs) == 3:
                v = mb.conv(x=xs[0], weight=xs[1], bias=xs[2], pad_type='same')
            elif n.op_type == 'Relu' and not a and len(xs) == 1:
                v = mb.relu(x=xs[0])
            elif n.op_type == 'Add' and not a and len(xs) == 2:
                v = mb.add(x=xs[0], y=xs[1])
            elif n.op_type == 'DepthToSpace' and a == {'blocksize': 2, 'mode': b'DCR'} and len(xs) == 1 and tuple(xs[0].shape) == (1, 4, 128, 128):
                # With a single output channel, DCR and CRD have identical layouts.
                v = mb.depth_to_space(x=xs[0], block_size=2)
            elif n.op_type == 'Clip' and not a and len(xs) == 3 and float(xs[1].item()) == 0 and float(xs[2].item()) == 1:
                v = mb.clip(x=xs[0], alpha=np.float32(0), beta=np.float32(1), name='upscaled')
            else:
                raise ValueError(f'Unsupported ArtCNN node/attributes: {n.name} {a}')
            values[n.output[0]] = v
        return values['output']

    return mil


def fixtures():
    y, x = np.indices(SHAPE[2:])
    rng = np.random.default_rng(20261208)
    source = np.sin(x / 8) * .17 + np.cos(y / 11) * .15 + (x // 8 % 2) * .05 + .45
    source = np.round(source * 31) / 31
    source[5:23, 8:50] = .06
    source[8:21:3, 10:48] = .94
    return {'flat': np.full(SHAPE, .5, np.float32), 'noise': rng.uniform(0, 1, SHAPE).astype(np.float32),
            'edges-text-gradients': source.astype(np.float32)[None, None],
            'checker-inversion': ((x // 4 + y // 8) % 2).astype(np.float32)[None, None]}


def reference(raw):
    opts = ort.SessionOptions()
    opts.intra_op_num_threads = 1
    return ort.InferenceSession(raw, sess_options=opts, providers=['CPUExecutionProvider'])


def model_parity(raw, model):
    ref = reference(raw)
    result = {}
    for label, src in fixtures().items():
        expected = ref.run(['output'], {'input': src})[0]
        actual = np.asarray(model.predict({'luma': src})['upscaled'], dtype=np.float32)
        if expected.shape != OUT_SHAPE or actual.shape != OUT_SHAPE or not np.isfinite(expected).all() or not np.isfinite(actual).all():
            raise ValueError(f'Invalid output: {label}')
        delta = np.abs(actual - expected)
        metrics = {'max_abs': float(delta.max()), 'mean_abs': float(delta.mean()), 'p99_abs': float(np.quantile(delta, .99))}
        if metrics['max_abs'] > .02 or metrics['mean_abs'] > .0015 or metrics['p99_abs'] > .0075:
            raise ValueError(f'ONNX/Core ML FP16 parity failed: {label} {metrics}')
        result[label] = metrics
    return result


def convert(raw, graph_check):
    precision = ct.precision.FLOAT16
    model = ct.convert(program(raw), source='milinternal', convert_to='mlprogram', minimum_deployment_target=ct.target.iOS18,
                       compute_precision=precision, skip_model_load=graph_check, compute_units=ct.ComputeUnit.CPU_ONLY)
    spec = model.get_spec()
    for feature, name, shape in ((spec.description.input[0], 'luma', SHAPE),
                                  (spec.description.output[0], 'upscaled', OUT_SHAPE)):
        arr = feature.type.multiArrayType
        if feature.name != name or tuple(arr.shape) != shape or arr.dataType != ct.proto.FeatureTypes_pb2.ArrayFeatureType.FLOAT32:
            raise ValueError(f'Unexpected Core ML signature: {feature}')
    return model


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument('--assets', type=Path, required=True)
    cli.add_argument('--output', type=Path)
    cli.add_argument('--graph-check', action='store_true', help='Validate conversion and ONNX shape only; emits no deployable output')
    a = cli.parse_args()
    if a.graph_check == bool(a.output):
        cli.error('Choose exactly one of --graph-check and --output')
    if not a.graph_check and sys.platform != 'darwin':
        raise SystemExit('macOS required: real Core ML parity is mandatory')
    license_bytes = verify((a.assets / 'LICENSE-ArtCNN.txt').read_bytes(), LICENSE_SHA256)
    if a.graph_check:
        for filename, digest in MODELS.items():
            raw = verify((a.assets / filename).read_bytes(), digest)
            convert(raw, True)
            ref = reference(raw)
            for x in fixtures().values():
                out = ref.run(['output'], {'input': x})[0]
                assert out.shape == OUT_SHAPE and np.isfinite(out).all()
            print(filename, 'graph/ONNX execution verified; Apple parity not run', flush=True)
        return
    if a.output.exists():
        raise FileExistsError(a.output)
    a.output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=a.output.parent) as tmp:
        stage = Path(tmp) / 'assets'
        stage.mkdir()
        report = {}
        for filename, digest in MODELS.items():
            name = Path(filename).stem
            raw = verify((a.assets / filename).read_bytes(), digest)
            model = convert(raw, False)
            model.author = 'João Chrisóstomo (Artoriuz) and upstream contributors'
            model.license = 'MIT; see LICENSE-ArtCNN.txt'
            model.short_description = 'ArtCNN v1.6.2: 2x luma upscale; lab only'
            package = stage / (name + '.mlpackage')
            model.save(str(package))
            del model
            loaded = ct.models.MLModel(str(package), compute_units=ct.ComputeUnit.CPU_ONLY)
            report[name] = model_parity(raw, loaded)
            print(name, json.dumps(report[name], sort_keys=True), flush=True)
            del loaded
        (stage / 'LICENSE-ArtCNN.txt').write_bytes(license_bytes)
        manifest = {'version': TAG, 'source': 'https://github.com/Artoriuz/ArtCNN/releases/tag/' + TAG,
                    'sha256': MODELS, 'license_sha256': LICENSE_SHA256,
                    'live_enabled': False, 'input_name': 'luma', 'input_shape': SHAPE,
                    'output_name': 'upscaled', 'output_shape': OUT_SHAPE, 'io': 'float32', 'compute': 'float16',
                    'parity': {'backend': 'Core ML CPU_ONLY vs ONNX Runtime CPU', 'fixtures': report},
                    'coremltools_version': ct.__version__, 'onnxruntime_version': ort.__version__}
        (stage / 'manifest.json').write_text(json.dumps(manifest, indent=2) + '\n', encoding='utf-8')
        stage.rename(a.output)


if __name__ == '__main__':
    main()
