pragma circom 2.2.3;
template Leaf() {
    signal input {max} a;
    signal output c;
    assert(a.max == 3);
    c <== a;
}
template Mid() {
    signal input {max} a;
    signal output c;
    signal {max} b;
    b.max = a.max + 1;
    b <== a;
    component l = Leaf();
    l.a <== b;
    c <== l.c;
}
template Top() {
    signal input a;
    signal output c;
    signal {max} t;
    t.max = 3;
    t <== a;
    component m = Mid();
    m.a <== t;
    c <== m.c;
}
component main = Top();
