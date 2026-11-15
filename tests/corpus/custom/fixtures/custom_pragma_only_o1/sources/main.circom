pragma circom 2.2.3;
pragma custom_templates;

// The pragma without custom templates still writes the two custom gates sections, empty.
template Main() {
    signal input a;
    signal output o;
    o <== a * a;
}

component main = Main();
