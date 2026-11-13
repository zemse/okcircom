pragma circom 2.2.3;

// A bus field tag assigned under a condition unknown at constraint generation.
bus Flag() {
    signal {binary} v;
}

template Unreachable() {
    signal input x;
    Flag f;
    if (x == 0) {
        f.v.binary = 1;
    }
    f.v <== x;
}

component main = Unreachable();
