pragma circom 2.2.3;

// A tag of a subcomponent's bus output written from outside.
bus Word() {
    signal w;
}

template Source() {
    signal input x;
    Word output {maxbit} out;
    out.w <== x;
}

template OutputModified() {
    signal input x;
    component s = Source();
    s.x <== x;
    s.out.maxbit = 3;
}

component main = OutputModified();
