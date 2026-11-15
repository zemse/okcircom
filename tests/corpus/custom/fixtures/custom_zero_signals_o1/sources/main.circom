pragma circom 2.2.3;
pragma custom_templates;

// A custom template without inputs and one without outputs.
template custom Source(v) {
    signal output o;
    o <-- v;
}

template custom Sink() {
    signal input a;
    signal input b;
}

template Main() {
    signal input a;
    signal output o;
    component s = Source(7);
    component k = Sink();
    k.a <== a;
    k.b <== s.o;
    o <== s.o * a;
}

component main = Main();
