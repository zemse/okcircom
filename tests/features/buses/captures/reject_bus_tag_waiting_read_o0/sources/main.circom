pragma circom 2.2.3;

// A bus output of a subcomponent read before its tagged bus input is assigned.
bus Word() {
    signal w;
}

template Copy() {
    Word input {maxbit} b;
    Word output c;
    c <== b;
}

template WaitingRead() {
    signal input i;
    signal output o;
    Word {maxbit} b;
    b.maxbit = 1;
    b.w <== i;
    component s = Copy();
    o <== s.c.w;
    s.b <== b;
}

component main = WaitingRead();
