pragma circom 2.2.3;
pragma custom_templates;

// Two specializations of one custom gate; its parameters are written in name order (j before k).
template custom Gate(k, j) {
    signal input a;
    signal input b;
    signal output c;
    c <-- a * b + k - j;
}

template Main() {
    signal input x;
    signal input y;
    signal output z;
    component g = Gate(7, 3);
    g.a <== x;
    g.b <== y;
    z <== g.c * 2;
    component h = Gate(1, 2);
    h.a <== z;
    h.b <== g.c;
}

component main = Main();
