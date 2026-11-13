pragma circom 2.2.3;

// A tag of a subcomponent's bus input read from outside.
bus Word() {
    signal w;
}

template Sink() {
    Word input {maxbit} in;
    signal output o;
    o <== in.w;
}

template InputAccessed() {
    signal input x;
    Word {maxbit} w;
    w.maxbit = 8;
    w.w <== x;
    component s = Sink();
    s.in <== w;
    var m = s.in.maxbit;
}

component main = InputAccessed();
