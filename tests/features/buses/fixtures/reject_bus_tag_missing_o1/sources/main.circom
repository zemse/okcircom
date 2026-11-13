pragma circom 2.2.3;

// A subcomponent's input bus field requires a tag its assigned value lacks.
bus Flag() {
    signal {binary} v;
    signal w;
}

template Sink() {
    Flag input f;
    signal output o;
    o <== f.v * f.w;
}

template Missing() {
    signal input i;
    signal output o;
    component s = Sink();
    s.f.w <== i;
    s.f.v <== i;
    o <== s.o;
}

component main = Missing();
