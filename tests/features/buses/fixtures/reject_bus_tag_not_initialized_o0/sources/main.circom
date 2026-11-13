pragma circom 2.2.3;

// A bus field tag read before it has a value or its field is assigned.
bus Flag() {
    signal {binary} v;
}

template NotInitialized() {
    signal input i;
    signal output o;
    Flag f;
    o <== i * f.v.binary;
    f.v <== i;
}

component main = NotInitialized();
