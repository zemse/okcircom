pragma circom 2.2.3;

// A tag of an input bus written inside its template.
bus Word() {
    signal w;
}

template Sink() {
    Word input {maxbit} b;
    signal output o;
    b.maxbit = 1;
    o <== b.w;
}

template TagInput() {
    signal input i;
    signal output o;
    Word {maxbit} b;
    b.maxbit = 1;
    b.w <== i;
    component s = Sink();
    s.b <== b;
    o <== s.o;
}

component main = TagInput();
