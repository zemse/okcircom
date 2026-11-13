pragma circom 2.2.3;

// A member that is neither a field nor a declared tag of a bus field.
bus Flag() {
    signal {binary} v;
}

template NotFound() {
    signal input x;
    Flag f;
    f.v.maxbit = 1;
    f.v <== x;
}

component main = NotFound();
