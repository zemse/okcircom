pragma circom 2.2.3;
pragma custom_templates;

template custom G() {
    signal input a;
    signal output o;
    o <== a;
}

template custom K() {
    signal input a;
    signal output o;
    component g = G();
    o <-- a;
}

template Main() {
    signal input a;
    signal output o;
    component g = G();
    component k = K();
    g.a <== a;
    k.a <== g.o;
    o <== k.o;
}

component main = Main();
