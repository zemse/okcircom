pragma circom 2.2.3;
pragma custom_templates;

template custom G() {
    signal input a;
    signal input unused;
    signal output o;
    o <-- a * 2;
}

template Plain() {
    signal input a;
    signal input unused;
    signal output o;
    o <-- a * 2;
}

template Main() {
    signal input a;
    signal output o;
    component g = G();
    component p = Plain();
    g.a <== a;
    g.unused <== a;
    p.a <== g.o;
    p.unused <== a;
    o <== p.o;
}

component main = Main();
