pragma circom 2.2.3;

// Main with a tagged bus input (T2051).
bus B() {
    signal x;
    signal y;
}

template T() {
    B input {binary} b;
    signal output o;
    o <== b.x * b.y;
}

component main = T();
