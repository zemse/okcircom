pragma circom 2.2.3;
pragma custom_templates;

template custom G(k) {
    signal input a;
    signal output o;
    log("gate", k, a);
    o <-- a + k;
}

template Main() {
    signal input a;
    signal output o;
    component g = G(3);
    g.a <== a;
    o <== g.o;
}

component main = Main();
