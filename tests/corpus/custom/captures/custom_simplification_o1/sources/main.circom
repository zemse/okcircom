pragma circom 2.2.3;
pragma custom_templates;

// O1 keeps every custom component signal: equalities and constants on them stay rows.
template custom Gate() {
    signal input a;
    signal input b;
    signal output c;
    signal output d;
    c <-- a + b;
    d <-- a - b;
}

template Main() {
    signal input x;
    signal input y;
    signal output o;
    signal t;
    component g = Gate();
    g.a <== x;
    g.b <== 3;
    t <== g.c;
    o <== t + g.d + y;
}

component main = Main();
