pragma circom 2.2.3;
pragma custom_templates;

template custom G() {
    signal input a;
    signal output o;
    signal t;
    t <-- a;
    o <-- t;
}

template custom K() {
    signal input a;
    signal output o;
    signal w, v;
    w <-- a;
    v <-- w;
    o <-- v;
}

template Main() {
    signal input a;
    signal output o;
    component g = G();
    component k = K();
    g.a <== a;
    k.a <== g.o;
    o <== k.o * g.o;
}

component main = Main();
