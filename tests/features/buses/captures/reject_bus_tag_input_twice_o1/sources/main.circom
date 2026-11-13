pragma circom 2.2.3;

// Elements of a tagged bus input array assigned values with different tag values.
bus Word() {
    signal w;
}

template Sink() {
    Word input {maxbit} b[2];
    signal output o;
    o <== b[0].w * b[1].w;
}

template InputTwice() {
    signal input i;
    signal output o;
    Word {maxbit} b1;
    b1.maxbit = 1;
    b1.w <== i;
    Word {maxbit} b2;
    b2.maxbit = 2;
    b2.w <== i;
    component s = Sink();
    s.b[0] <== b1;
    s.b[1] <== b2;
    o <== s.o;
}

component main = InputTwice();
