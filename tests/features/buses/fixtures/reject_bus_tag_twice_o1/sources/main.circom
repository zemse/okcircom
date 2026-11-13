pragma circom 2.2.3;

// A bus tag given two values.
bus Word() {
    signal w;
}

template Twice() {
    signal input i;
    signal output o;
    Word {maxbit} b;
    b.maxbit = 1;
    b.maxbit = 2;
    b.w <== i;
    o <== b.w;
}

component main = Twice();
