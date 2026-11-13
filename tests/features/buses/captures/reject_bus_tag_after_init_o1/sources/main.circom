pragma circom 2.2.3;

// A bus tag written after the whole bus is assigned.
bus Word() {
    signal w;
}

template AfterInit() {
    signal input i;
    signal output o;
    Word {maxbit} b;
    Word c;
    c.w <== i;
    b <== c;
    b.maxbit = 1;
    o <== b.w;
}

component main = AfterInit();
