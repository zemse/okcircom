pragma circom 2.2.3;

// Main with a bus input whose nested field declares a tag (T2051).
bus Inner() {
    signal {maxbit} v;
}

bus Outer() {
    Inner i;
    signal w;
}

template T() {
    Outer input b;
    signal output o;
    o <== b.i.v + b.w;
}

component main = T();
