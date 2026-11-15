pragma circom 2.2.3;
pragma custom_templates;

template custom G() {
    signal input a;
    signal output o;
    o <-- a;
}
