pragma circom 2.0.0;
pragma custom_templates;

template custom G() {
    signal input a;
    signal output o;
    o <-- a;
}
